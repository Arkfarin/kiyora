#![allow(clippy::unwrap_used)]

//! Regression for the verified-media half of automatic playback caching.
//! `Backend` schedules an unpinned DownloadForOffline after real audio starts;
//! a service fixture can exercise that request and the disk replay path without
//! requiring a system audio device or pretending a remote stream is cached.

use sha2::{Digest, Sha256};
use std::{io::Read, time::Duration};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_core::{
    Context, DownloadInfo, DownloadState, EventBus, Mutation, VaultRequest, VaultResponse,
    VaultService,
};
use vault_db::{Binding, Database};
use vault_domain::{Action, ChatId, Metadata, Source, UserId};
use vault_media::{CacheManager, PlaybackInput, PlaybackMetadata, PreparedPlayback};
use vault_protocol::{Record, VaultInit, encode_text};
use vault_sync::{RuntimeMode, SyncEngine};
use vault_telegram::Telegram;
use vault_testkit::{FakeServer, Faults};

fn wav_fixture() -> Vec<u8> {
    let samples = 48_000u32;
    let mut wav = Vec::with_capacity(44 + samples as usize * 2);
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&(36 + samples * 2).to_le_bytes());
    wav.extend_from_slice(b"WAVEfmt ");
    wav.extend_from_slice(&16u32.to_le_bytes());
    wav.extend_from_slice(&1u16.to_le_bytes());
    wav.extend_from_slice(&1u16.to_le_bytes());
    wav.extend_from_slice(&48_000u32.to_le_bytes());
    wav.extend_from_slice(&96_000u32.to_le_bytes());
    wav.extend_from_slice(&2u16.to_le_bytes());
    wav.extend_from_slice(&16u16.to_le_bytes());
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&(samples * 2).to_le_bytes());
    for sample in 0..samples {
        wav.extend_from_slice(&((sample % 1000) as i16 - 500).to_le_bytes());
    }
    wav
}

fn start_service(
    server: &FakeServer,
    binding: Binding,
    profile_id: Uuid,
    database_path: &std::path::Path,
    cache: CacheManager,
) -> VaultService {
    VaultService::start_with_cache(
        SyncEngine::new(
            server.client().unwrap(),
            Database::open(database_path, binding).unwrap(),
            "auto-cache-replay".into(),
        ),
        Context {
            profile_id,
            session_id: Uuid::new_v4(),
            vault_id: Some(binding.vault_id),
        },
        EventBus::default(),
        cache,
    )
}

#[allow(clippy::expect_used, reason = "timeout is a test assertion")]
async fn wait_online(service: &VaultService) {
    let mut status = service.status_changes();
    tokio::time::timeout(Duration::from_secs(5), async {
        while status.borrow_and_update().mode != RuntimeMode::OnlineReady {
            status.changed().await.unwrap();
        }
    })
    .await
    .expect("service never became online");
}

#[allow(clippy::expect_used, reason = "timeout is a test assertion")]
async fn wait_cached(
    service: &VaultService,
    download: Uuid,
    track: Uuid,
    source: Uuid,
) -> DownloadInfo {
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let info = service.download_status(download, track, source).unwrap();
            match info.state {
                DownloadState::FullyCached => return info,
                DownloadState::Queued | DownloadState::Downloading => {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                state => panic!("automatic cache transfer ended in {state:?}"),
            }
        }
    })
    .await
    .expect("automatic cache transfer did not finish")
}

#[tokio::test]
#[allow(
    clippy::expect_used,
    reason = "offline decoder readiness timeout is a test assertion"
)]
async fn verified_automatic_cache_survives_reopen_and_primes_decoder_without_network() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let token = CancellationToken::new();
    let transport = server.client().unwrap();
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
    SyncEngine::new(
        transport,
        Database::memory(binding).unwrap(),
        "setup".into(),
    )
    .initialize(&token)
    .await
    .unwrap();

    let temp = tempfile::tempdir().unwrap();
    let database_path = temp.path().join("vault.sqlite");
    let cache_path = temp.path().join("cache");
    let profile = Uuid::new_v4();
    let cache = CacheManager::open(&cache_path, 4_000_000).unwrap();
    let service = start_service(&server, binding, profile, &database_path, cache.clone());
    wait_online(&service).await;

    let wav = wav_fixture();
    let digest = hex::encode(Sha256::digest(&wav));
    let remote = server
        .add_incoming_document("replay.wav".into(), "audio/wav".into(), wav.clone())
        .unwrap();
    let track = Uuid::new_v4();
    let source = Uuid::new_v4();
    service
        .request(
            VaultRequest::Mutate(Box::new(Mutation {
                op_id: Uuid::new_v4(),
                entity_id: track,
                action: Action::TrackRegister {
                    metadata: Metadata {
                        title: "Offline replay".into(),
                        duration_ms: 1_000,
                        ..Default::default()
                    },
                    source: Source {
                        source_id: source,
                        chat_id: binding.chat_id,
                        message_id: remote.id,
                        sha256: Some(digest.clone()),
                        size_bytes: Some(wav.len() as u64),
                    },
                },
            })),
            &token,
        )
        .await
        .unwrap();
    service.request(VaultRequest::Sync, &token).await.unwrap();

    // A playback source resolves as remote before a full verified cache exists.
    let input = service.playback_input(track, source, &token).await.unwrap();
    assert!(
        cache
            .acquire_for_playback(&format!("{track}:{source}"))
            .unwrap()
            .is_none()
    );
    let PlaybackInput::Remote(stream) = input else {
        panic!("uncached source must be remote");
    };
    let header = tokio::task::spawn_blocking(move || {
        let mut reader = stream.reader(CancellationToken::new());
        let mut header = [0u8; 12];
        reader.read_exact(&mut header).unwrap();
        header
    })
    .await
    .unwrap();
    assert_eq!(&header[..], &wav[..12]);
    let streamed_calls = server.download_calls().unwrap();
    assert!(
        streamed_calls > 0,
        "remote playback must fetch encoded bytes"
    );

    // Matches the backend's automatic post-playback request (unpinned).
    let download = Uuid::new_v4();
    let admitted = service
        .request(
            VaultRequest::DownloadForOffline {
                download_id: download,
                track_id: track,
                source_id: source,
                pinned: false,
            },
            &token,
        )
        .await
        .unwrap();
    assert!(matches!(admitted, VaultResponse::Download(_)));
    let completed = wait_cached(&service, download, track, source).await;
    assert_eq!(completed.bytes_downloaded, wav.len() as u64);
    assert_eq!(completed.total_bytes, Some(wav.len() as u64));
    assert!(!completed.pinned);
    let network_calls = server.download_calls().unwrap();
    assert!(
        network_calls > streamed_calls,
        "full cache must fetch media"
    );
    assert_eq!(cache.stats().unwrap().entries, 1);

    service.shutdown().await.unwrap();
    drop(service);
    drop(cache);
    server
        .set_faults(Faults {
            offline: true,
            ..Default::default()
        })
        .unwrap();

    // A new manager and service simulate the next process: indexed media must
    // survive, pass SHA-256 validation, and remain usable with Telegram offline.
    let reopened = CacheManager::open(&cache_path, 4_000_000).unwrap();
    let restarted = start_service(&server, binding, profile, &database_path, reopened.clone());
    let stored = restarted.reader().track(track).await.unwrap().unwrap();
    assert!(stored.sources.contains_key(&source));
    let offline_status = restarted
        .download_status(Uuid::new_v4(), track, source)
        .unwrap();
    assert_eq!(offline_status.state, DownloadState::FullyCached);
    assert_eq!(offline_status.bytes_downloaded, wav.len() as u64);
    assert!(!offline_status.pinned);

    let key = format!("{track}:{source}");
    let lease = reopened.acquire_for_playback(&key).unwrap().unwrap();
    assert_eq!(lease.entry.sha256, digest);
    assert_eq!(lease.entry.size_bytes, wav.len() as u64);
    assert_eq!(std::fs::read(&lease.path).unwrap(), wav);
    let (duration_ms, samples) = vault_media::decode_all(&lease.path).unwrap();
    assert_eq!(duration_ms, 1000);
    assert_eq!(samples, 48_000);
    let prepared = PreparedPlayback::start(
        PlaybackMetadata {
            track_id: track,
            title: "Offline replay".into(),
            performer: String::new(),
            duration_ms: 1000,
        },
        PlaybackInput::Cached(lease),
        0,
    )
    .unwrap();
    tokio::time::timeout(Duration::from_secs(5), async {
        while !prepared.is_ready() {
            assert!(
                prepared.failure().is_none(),
                "offline decoder rejected verified media"
            );
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("offline decoder was not primed");
    assert_eq!(server.download_calls().unwrap(), network_calls);
    drop(prepared);
    restarted.shutdown().await.unwrap();

    // A matching file length is insufficient: an offline playback probe must
    // refuse altered bytes rather than feeding an unverified decoder input.
    let verified = reopened.acquire_for_playback(&key).unwrap().unwrap();
    let cached_path = verified.path.clone();
    drop(verified);
    let mut altered = wav;
    altered[44] ^= 1;
    std::fs::write(cached_path, altered).unwrap();
    assert!(reopened.acquire_for_playback(&key).unwrap().is_none());
    assert_eq!(server.download_calls().unwrap(), network_calls);
}
