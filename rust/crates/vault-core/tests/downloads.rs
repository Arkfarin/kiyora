#![allow(clippy::unwrap_used)]

use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_core::*;
use vault_db::{Binding, Database};
use vault_domain::{ChatId, UserId};
use vault_sync::SyncEngine;
use vault_testkit::FakeServer;

#[tokio::test]
async fn status_discovers_queued_automatic_download_by_source() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let dir = tempfile::tempdir().unwrap();
    let service = VaultService::start_with_cache(
        SyncEngine::new(
            server.client().unwrap(),
            Database::memory(binding).unwrap(),
            "fixture".into(),
        ),
        Context {
            profile_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            vault_id: None,
        },
        EventBus::default(),
        vault_media::CacheManager::open(dir.path(), 2_000_000).unwrap(),
    );
    let token = CancellationToken::new();
    let request = |download_id, track_id, source_id| VaultRequest::DownloadForOffline {
        download_id,
        track_id,
        source_id,
        pinned: false,
    };
    // Reserve both automatic slots without yielding to the actor. The third
    // request must go through actual queue admission, not a fabricated job.
    let mut first = Box::pin(service.request(
        request(Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4()),
        &token,
    ));
    let mut second = Box::pin(service.request(
        request(Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4()),
        &token,
    ));
    for pending in [&mut first, &mut second] {
        tokio::select! {
            biased;
            _ = pending => panic!("automatic slot unexpectedly completed"),
            _ = std::future::ready(()) => {}
        }
    }
    let (job, track, source) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
    assert!(matches!(
        service
            .request(request(job, track, source), &token)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Queued,
            ..
        })
    ));
    let status = |download_id, source_id| {
        service.request(
            VaultRequest::GetDownloadStatus {
                download_id,
                track_id: track,
                source_id,
            },
            &token,
        )
    };
    assert!(matches!(status(Uuid::new_v4(), source).await.unwrap(),
        VaultResponse::Download(DownloadInfo { download_id, state: DownloadState::Queued, .. }) if download_id == job));
    assert!(matches!(
        status(Uuid::new_v4(), Uuid::new_v4()).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::RemoteOnly,
            ..
        })
    ));
    assert!(matches!(
        service
            .request(VaultRequest::CancelDownload { download_id: job }, &token)
            .await
            .unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::Cancelled,
            ..
        })
    ));
    assert!(matches!(
        status(Uuid::new_v4(), source).await.unwrap(),
        VaultResponse::Download(DownloadInfo {
            state: DownloadState::RemoteOnly,
            ..
        })
    ));
    drop(first);
    drop(second);
    service.shutdown().await.unwrap();
}
