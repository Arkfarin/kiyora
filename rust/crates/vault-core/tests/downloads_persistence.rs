#![allow(clippy::unwrap_used)]

use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_core::{
    Context, DownloadInfo, DownloadState, ErrorCode, EventBus, VaultRequest, VaultResponse,
    VaultService,
};
use vault_db::{Binding, Database};
use vault_domain::{ChatId, UserId};
use vault_sync::SyncEngine;
use vault_testkit::FakeServer;

fn start(
    server: &FakeServer,
    binding: Binding,
    profile_id: Uuid,
    database_path: &std::path::Path,
    cache_path: &std::path::Path,
) -> VaultService {
    VaultService::start_with_cache(
        SyncEngine::new(
            server.client().unwrap(),
            Database::open(database_path, binding).unwrap(),
            "download-recovery-test".into(),
        ),
        Context {
            profile_id,
            session_id: Uuid::new_v4(),
            vault_id: Some(binding.vault_id),
        },
        EventBus::default(),
        vault_media::CacheManager::open(cache_path, 10_000_000).unwrap(),
    )
}

#[tokio::test]
async fn queued_manual_download_survives_restart_and_cancel_is_durable() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    // No initialized remote vault: explicit offline intents must still be
    // accepted locally and must never trigger an unauthorized network fetch.
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let dir = tempfile::tempdir().unwrap();
    let database_path = dir.path().join("vault.sqlite");
    let cache_path = dir.path().join("cache");
    let profile_id = Uuid::new_v4();
    let id = Uuid::new_v4();
    let track = Uuid::new_v4();
    let source = Uuid::new_v4();
    let request = VaultRequest::DownloadForOffline {
        download_id: id,
        track_id: track,
        source_id: source,
        pinned: true,
    };
    let cancel = CancellationToken::new();

    let first = start(&server, binding, profile_id, &database_path, &cache_path);
    assert!(matches!(
        first.request(request.clone(), &cancel).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Queued,
            ..
        })
    ));
    assert_eq!(first.downloads().unwrap().len(), 1);
    first.shutdown().await.unwrap();
    drop(first);

    let second = start(&server, binding, profile_id, &database_path, &cache_path);
    // Replaying the same operation ID is a read of durable state, not a
    // second job. The request also waits until journal recovery has finished.
    assert!(matches!(
        second.request(request.clone(), &cancel).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Queued,
            ..
        })
    ));
    let restored = second.downloads().unwrap();
    assert_eq!(restored.len(), 1);
    assert_eq!(restored[0].download_id, id);
    assert!(matches!(
        second
            .request(VaultRequest::CancelDownload { download_id: id }, &cancel)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Cancelled,
            ..
        })
    ));
    second.shutdown().await.unwrap();
    drop(second);

    let third = start(&server, binding, profile_id, &database_path, &cache_path);
    assert!(matches!(
        third.request(request, &cancel).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Cancelled,
            ..
        })
    ));
    let final_jobs = third.downloads().unwrap();
    assert_eq!(final_jobs.len(), 1);
    assert_eq!(final_jobs[0].state, DownloadState::Cancelled);
    assert_eq!(server.download_calls().unwrap(), 0);
    third.shutdown().await.unwrap();
}

#[tokio::test]
async fn durable_queue_is_bounded_and_never_crosses_profile_id() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let dir = tempfile::tempdir().unwrap();
    let database_path = dir.path().join("vault.sqlite");
    let cache_path = dir.path().join("cache");
    let profile_id = Uuid::new_v4();
    let service = start(&server, binding, profile_id, &database_path, &cache_path);
    let cancel = CancellationToken::new();
    let mut first_request = None;
    for index in 0..64 {
        let request = VaultRequest::DownloadForOffline {
            download_id: Uuid::new_v4(),
            track_id: Uuid::new_v4(),
            source_id: Uuid::new_v4(),
            pinned: true,
        };
        if index == 0 {
            first_request = Some(request.clone());
        }
        let response = service.request(request, &cancel).await.unwrap();
        assert!(matches!(
            response,
            VaultResponse::Download(DownloadInfo {
                state: DownloadState::Queued,
                ..
            })
        ));
    }
    let overflow = service
        .request(
            VaultRequest::DownloadForOffline {
                download_id: Uuid::new_v4(),
                track_id: Uuid::new_v4(),
                source_id: Uuid::new_v4(),
                pinned: true,
            },
            &cancel,
        )
        .await
        .unwrap_err();
    assert_eq!(overflow.code, ErrorCode::Backpressure);
    service.shutdown().await.unwrap();
    drop(service);

    let same = start(&server, binding, profile_id, &database_path, &cache_path);
    // Explicit download submission waits for SQLite replay to complete.
    assert!(matches!(
        same.request(first_request.unwrap(), &cancel).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Queued,
            ..
        })
    ));
    assert_eq!(same.downloads().unwrap().len(), 64);
    same.shutdown().await.unwrap();
    drop(same);

    let other = start(
        &server,
        binding,
        Uuid::new_v4(),
        &database_path,
        &cache_path,
    );
    // A fresh profile must not reveal queued work from another profile even
    // if both use the same database binding in this deliberately strict test.
    assert!(other.downloads().unwrap().is_empty());
    other.shutdown().await.unwrap();
    assert_eq!(server.download_calls().unwrap(), 0);
}

#[tokio::test]
async fn completed_receipt_never_claims_evicted_media_is_still_downloaded() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let dir = tempfile::tempdir().unwrap();
    let database_path = dir.path().join("vault.sqlite");
    let cache_path = dir.path().join("cache");
    let profile_id = Uuid::new_v4();
    let info = DownloadInfo {
        download_id: Uuid::new_v4(),
        track_id: Uuid::new_v4(),
        state: DownloadState::FullyCached,
        bytes_downloaded: 40,
        total_bytes: Some(40),
        pinned: true,
    };
    let source = Uuid::new_v4();
    {
        let mut db = Database::open(&database_path, binding).unwrap();
        db.set_local_setting(
            &format!("offline-downloads.v1:{profile_id}"),
            &serde_json::json!([{"source_id": source, "info": info}]).to_string(),
        )
        .unwrap();
    }
    let service = start(&server, binding, profile_id, &database_path, &cache_path);
    let cancel = CancellationToken::new();
    assert!(matches!(
        service
            .request(
                VaultRequest::DownloadForOffline {
                    download_id: info.download_id,
                    track_id: info.track_id,
                    source_id: source,
                    pinned: true,
                },
                &cancel,
            )
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::FullyCached,
            ..
        })
    ));
    assert_eq!(
        service
            .download_status(info.download_id, info.track_id, source)
            .unwrap()
            .state,
        DownloadState::RemoteOnly,
    );
    service.shutdown().await.unwrap();
}

#[tokio::test]
async fn pause_and_resume_are_durable_idempotent_and_preserve_source_exclusivity() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("vault.sqlite");
    let cache = dir.path().join("cache");
    let profile = Uuid::new_v4();
    let id = Uuid::new_v4();
    let track = Uuid::new_v4();
    let source = Uuid::new_v4();
    let cancel = CancellationToken::new();
    let request = VaultRequest::DownloadForOffline {
        download_id: id,
        track_id: track,
        source_id: source,
        pinned: true,
    };
    let first = start(&server, binding, profile, &db, &cache);
    assert!(matches!(
        first.request(request.clone(), &cancel).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Queued,
            ..
        })
    ));
    for _ in 0..2 {
        assert!(matches!(
            first
                .request(VaultRequest::PauseDownload { download_id: id }, &cancel)
                .await
                .unwrap(),
            VaultResponse::Download(DownloadInfo {
                state: DownloadState::Paused,
                ..
            })
        ));
    }
    assert!(matches!(
        first.request(request.clone(), &cancel).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Paused,
            ..
        })
    ));
    assert_eq!(
        first
            .request(
                VaultRequest::DownloadForOffline {
                    download_id: Uuid::new_v4(),
                    track_id: track,
                    source_id: source,
                    pinned: true,
                },
                &cancel,
            )
            .await
            .unwrap_err()
            .code,
        ErrorCode::Conflict
    );
    first.shutdown().await.unwrap();
    drop(first);

    let second = start(&server, binding, profile, &db, &cache);
    assert!(matches!(
        second
            .request(VaultRequest::PauseDownload { download_id: id }, &cancel)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Paused,
            ..
        })
    ));
    assert!(matches!(
        second
            .request(VaultRequest::ResumeDownload { download_id: id }, &cancel)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Queued,
            ..
        })
    ));
    assert!(matches!(
        second
            .request(VaultRequest::ResumeDownload { download_id: id }, &cancel)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Queued,
            ..
        })
    ));
    assert!(matches!(
        second
            .request(VaultRequest::PauseDownload { download_id: id }, &cancel)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Paused,
            ..
        })
    ));
    assert!(matches!(
        second
            .request(VaultRequest::CancelDownload { download_id: id }, &cancel)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Cancelled,
            ..
        })
    ));
    assert_eq!(
        second
            .request(VaultRequest::ResumeDownload { download_id: id }, &cancel)
            .await
            .unwrap_err()
            .code,
        ErrorCode::Conflict
    );
    second.shutdown().await.unwrap();
    drop(second);

    let third = start(&server, binding, profile, &db, &cache);
    assert!(matches!(
        third.request(request, &cancel).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Cancelled,
            ..
        })
    ));
    assert_eq!(server.download_calls().unwrap(), 0);
    third.shutdown().await.unwrap();
}

#[tokio::test]
async fn paused_manual_downloads_are_not_counted_as_live_queue_slots_on_recovery() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let dir = tempfile::tempdir().unwrap();
    let db = dir.path().join("vault.sqlite");
    let cache = dir.path().join("cache");
    let profile = Uuid::new_v4();
    let cancel = CancellationToken::new();
    let mut first_id = None;
    let first = start(&server, binding, profile, &db, &cache);
    for i in 0..72 {
        let id = Uuid::new_v4();
        if i == 0 {
            first_id = Some(id);
        }
        first
            .request(
                VaultRequest::DownloadForOffline {
                    download_id: id,
                    track_id: Uuid::new_v4(),
                    source_id: Uuid::new_v4(),
                    pinned: true,
                },
                &cancel,
            )
            .await
            .unwrap();
        first
            .request(VaultRequest::PauseDownload { download_id: id }, &cancel)
            .await
            .unwrap();
    }
    assert_eq!(first.downloads().unwrap().len(), 72);
    first.shutdown().await.unwrap();
    drop(first);
    let second = start(&server, binding, profile, &db, &cache);
    assert!(matches!(
        second
            .request(
                VaultRequest::PauseDownload {
                    download_id: first_id.unwrap()
                },
                &cancel
            )
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Paused,
            ..
        })
    ));
    assert_eq!(second.downloads().unwrap().len(), 72);
    assert!(
        second
            .downloads()
            .unwrap()
            .iter()
            .all(|i| i.state == DownloadState::Paused)
    );
    second.shutdown().await.unwrap();
}
