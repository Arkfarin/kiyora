#![allow(clippy::unwrap_used)]

use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_core::{Context, ErrorCode, EventBus, VaultRequest, VaultService};
use vault_db::{Binding, Database};
use vault_domain::{ChatId, UserId};
use vault_sync::SyncEngine;
use vault_testkit::FakeServer;

#[tokio::test]
async fn standalone_service_cannot_change_index_without_profile_config_transaction() {
    let binding = Binding {
        vault_id: Uuid::new_v4(),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let server = FakeServer::new(binding.chat_id, binding.owner_id);
    let dir = tempfile::tempdir().unwrap();
    let cache = vault_media::CacheManager::open(dir.path(), 4096).unwrap();
    let service = VaultService::start_with_cache(
        SyncEngine::new(
            server.client().unwrap(),
            Database::memory(binding).unwrap(),
            "quota-guard-test".into(),
        ),
        Context {
            profile_id: Uuid::new_v4(),
            session_id: Uuid::new_v4(),
            vault_id: Some(binding.vault_id),
        },
        EventBus::default(),
        cache.clone(),
    );
    let error = service
        .request(
            VaultRequest::SetCacheQuota { bytes: 256 },
            &CancellationToken::new(),
        )
        .await
        .unwrap_err();
    assert_eq!(error.code, ErrorCode::Conflict);
    assert_eq!(cache.stats().unwrap().quota_bytes, 4096);
    service.shutdown().await.unwrap();
}
