#![allow(clippy::unwrap_used)]

use sha2::{Digest, Sha256};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_core::*;
use vault_db::{Binding, Database};
use vault_domain::{ChatId, UserId};
use vault_protocol::{Record, VaultInit, encode_text};
use vault_sync::{RuntimeMode, SyncEngine};
use vault_telegram::Telegram;
use vault_testkit::FakeServer;

async fn wait_download(
    service: &VaultService,
    id: Uuid,
    track: Uuid,
    source: Uuid,
) -> DownloadInfo {
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let info = service.download_status(id, track, source).unwrap();
            if !matches!(
                info.state,
                DownloadState::Queued | DownloadState::Downloading
            ) {
                return info;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn corrupted_pinned_cache_repairs_only_after_lease_released() {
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
    let mut engine = SyncEngine::new(
        transport,
        Database::memory(binding).unwrap(),
        "setup".into(),
    );
    engine.initialize(&token).await.unwrap();
    let dir = tempfile::tempdir().unwrap();
    let cache = vault_media::CacheManager::open(dir.path().join("cache"), 2_000_000).unwrap();
    let service = VaultService::start_with_cache(
        SyncEngine::new(
            server.client().unwrap(),
            Database::memory(binding).unwrap(),
            "device".into(),
        ),
        Context {
            profile_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            vault_id: None,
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
    let path = dir.path().join("repair.wav");
    let mut wav = Vec::new();
    wav.extend(b"RIFF");
    wav.extend(16036u32.to_le_bytes());
    wav.extend(b"WAVEfmt ");
    wav.extend(16u32.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(8000u32.to_le_bytes());
    wav.extend(16000u32.to_le_bytes());
    wav.extend(2u16.to_le_bytes());
    wav.extend(16u16.to_le_bytes());
    wav.extend(b"data");
    wav.extend(16000u32.to_le_bytes());
    wav.extend(vec![0; 16000]);
    std::fs::write(&path, &wav).unwrap();
    let track = Uuid::new_v4();
    let source = Uuid::new_v4();
    assert!(matches!(
        service
            .request(
                VaultRequest::Import {
                    path: path.to_string_lossy().into_owned(),
                    track_id: track,
                    source_id: source,
                    op_id: Uuid::new_v4(),
                    allow_duplicate: false
                },
                &token
            )
            .await
            .unwrap(),
        VaultResponse::Command(_)
    ));
    service.request(VaultRequest::Sync, &token).await.unwrap();
    let key = format!("{track}:{source}");
    let digest = hex::encode(Sha256::digest(&wav));
    let lease = cache.insert(key.clone(), &path, &digest, true).unwrap();
    let old_path = lease.path.clone();
    // Same length: a size-only check would incorrectly report FullyCached.
    std::fs::write(&old_path, vec![7; wav.len()]).unwrap();
    assert_eq!(
        service
            .download_status(Uuid::new_v4(), track, source)
            .unwrap()
            .state,
        DownloadState::RemoteOnly
    );
    let request = |id| VaultRequest::DownloadForOffline {
        download_id: id,
        track_id: track,
        source_id: source,
        pinned: false,
    };
    let first = Uuid::new_v4();
    service.request(request(first), &token).await.unwrap();
    let failed = wait_download(&service, first, track, source).await;
    assert!(matches!(
        failed.state,
        DownloadState::FailedRetryable | DownloadState::FailedPermanent
    ));
    assert!(old_path.exists());
    assert!(cache.entries().unwrap()[0].pinned);
    drop(lease);
    let second = Uuid::new_v4();
    service.request(request(second), &token).await.unwrap();
    let repaired = wait_download(&service, second, track, source).await;
    assert_eq!(repaired.state, DownloadState::FullyCached);
    assert!(repaired.pinned);
    let verified = cache.acquire(&key).unwrap().unwrap();
    assert_eq!(std::fs::read(&verified.path).unwrap(), wav);
    assert_eq!(verified.entry.sha256, digest);
    assert_ne!(verified.path, old_path);
    assert!(!old_path.exists());
    drop(verified);
    assert_eq!(cache.clear_unpinned().unwrap(), 0);
    service.shutdown().await.unwrap();
}
