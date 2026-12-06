#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::time::{Duration, Instant};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_core::*;
use vault_db::{Binding, Database};
use vault_domain::{Action, ChatId, Metadata, Source, UserId};
use vault_protocol::{Record, VaultInit, encode_text};
use vault_sync::{RuntimeMode, SyncEngine};
use vault_telegram::Telegram;
use vault_testkit::{FakeServer, Faults};

#[derive(Clone, Copy)]
struct Track {
    id: Uuid,
    source: Uuid,
    download: Uuid,
}

fn request(track: Track, pinned: bool) -> VaultRequest {
    VaultRequest::DownloadForOffline {
        download_id: track.download,
        track_id: track.id,
        source_id: track.source,
        pinned,
    }
}

async fn wait_for(mut condition: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(3), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("condition not reached");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn slow_manual_and_automatic_transfers_do_not_starve_playback_source_resolution() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let transport = server.client().unwrap();
    let token = CancellationToken::new();
    transport
        .send_text(
            binding.chat_id,
            encode_text(&Record::Init(VaultInit {
                vault_id: binding.vault_id,
                owner_telegram_user_id: binding.owner_id,
                created_by: "kiyora".into(),
                created_at_utc: "2026-10-21T00:00:00Z".into(),
            }))
            .unwrap(),
            &token,
        )
        .await
        .unwrap();
    let mut setup = SyncEngine::new(
        transport,
        Database::memory(binding).unwrap(),
        "setup".into(),
    );
    setup.initialize(&token).await.unwrap();
    let dir = tempfile::tempdir().unwrap();
    let cache = vault_media::CacheManager::open(dir.path().join("cache"), 16_000_000).unwrap();
    let service = VaultService::start_with_cache(
        SyncEngine::new(
            server.client().unwrap(),
            Database::memory(binding).unwrap(),
            "priority".into(),
        ),
        Context {
            profile_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            vault_id: Some(binding.vault_id),
        },
        EventBus::default(),
        cache.clone(),
    );
    let mut status = service.status_changes();
    tokio::time::timeout(Duration::from_secs(5), async {
        while status.borrow_and_update().mode != RuntimeMode::OnlineReady {
            status.changed().await.unwrap();
        }
    })
    .await
    .unwrap();

    let mut tracks = vec![];
    for i in 0..6 {
        // These tests resolve encoded source inputs; decoder parsing is not
        // involved. Multiple distinct ranges ensure each transfer stays active.
        let bytes = vec![i as u8; 512 * 1024];
        let remote = server
            .add_incoming_document(format!("track-{i}.wav"), "audio/wav".into(), bytes.clone())
            .unwrap();
        let track = Track {
            id: Uuid::new_v4(),
            source: Uuid::new_v4(),
            download: Uuid::new_v4(),
        };
        service
            .request(
                VaultRequest::Mutate(Box::new(Mutation {
                    op_id: Uuid::new_v4(),
                    entity_id: track.id,
                    action: Action::TrackRegister {
                        metadata: Metadata {
                            title: format!("Track {i}"),
                            duration_ms: 1000,
                            ..Default::default()
                        },
                        source: Source {
                            source_id: track.source,
                            chat_id: binding.chat_id,
                            message_id: remote.id,
                            sha256: Some(vault_snapshot::digest(&bytes)),
                            size_bytes: Some(bytes.len() as u64),
                        },
                    },
                })),
                &token,
            )
            .await
            .unwrap();
        tracks.push(track);
    }
    service.request(VaultRequest::Sync, &token).await.unwrap();
    let before = server.download_calls().unwrap();
    server
        .set_faults(Faults {
            download_delay_ms: 5000,
            ..Default::default()
        })
        .unwrap();
    // Two automatic slots and one manual slot. Then both kinds of queued work.
    for (i, pinned) in [(0, false), (1, false), (2, true), (3, false), (4, true)] {
        let start = Instant::now();
        let response = tokio::time::timeout(
            Duration::from_secs(2),
            service.request(request(tracks[i], pinned), &token),
        )
        .await
        .expect("admission starved by delayed media")
        .unwrap();
        let VaultResponse::Download(info) = response else {
            panic!("expected download receipt")
        };
        assert_eq!(
            info.state,
            if i < 3 {
                DownloadState::Downloading
            } else {
                DownloadState::Queued
            }
        );
        eprintln!("admission {i}: {:?}", start.elapsed());
    }
    wait_for(|| server.download_calls().unwrap() >= before + 3).await;
    let state = |i: usize| {
        service
            .downloads()
            .unwrap()
            .into_iter()
            .find(|d| d.download_id == tracks[i].download)
            .unwrap()
            .state
    };
    assert_eq!(state(0), DownloadState::Downloading);
    assert_eq!(state(1), DownloadState::Downloading);
    assert_eq!(state(2), DownloadState::Downloading);
    assert_eq!(state(3), DownloadState::Queued);
    assert_eq!(state(4), DownloadState::Queued);

    // Resolve one unrelated and one actively downloading source. Neither
    // should await its slow range fetch. Actual decoder bytes may still wait
    // on the common per-range gate; this test measures source resolution.
    for i in [5, 0] {
        let start = Instant::now();
        let input = tokio::time::timeout(
            Duration::from_secs(2),
            service.playback_input(tracks[i].id, tracks[i].source, &token),
        )
        .await
        .expect("playback source resolution starved by delayed transfer")
        .unwrap();
        assert!(matches!(input, vault_media::PlaybackInput::Remote(_)));
        eprintln!("playback source {i}: {:?}", start.elapsed());
    }
    assert_eq!(state(2), DownloadState::Downloading);
    // Free one slot: pinned queued job must get it before queued automatic.
    service
        .request(
            VaultRequest::CancelDownload {
                download_id: tracks[2].download,
            },
            &token,
        )
        .await
        .unwrap();
    wait_for(|| state(4) == DownloadState::Downloading).await;
    assert_eq!(state(3), DownloadState::Queued);
    for i in [3, 4, 0, 1] {
        service
            .request(
                VaultRequest::CancelDownload {
                    download_id: tracks[i].download,
                },
                &token,
            )
            .await
            .unwrap();
    }
    wait_for(|| (0..5).all(|i| state(i) == DownloadState::Cancelled)).await;
    service.shutdown().await.unwrap();
    assert_eq!(cache.stats().unwrap().entries, 0);
}
