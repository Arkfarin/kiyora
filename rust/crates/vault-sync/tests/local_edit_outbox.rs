#![allow(clippy::unwrap_used)]
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_db::{Binding, CommandStatus, Database};
use vault_domain::*;
use vault_protocol::{Record, VaultInit, encode_text};
use vault_sync::SyncEngine;
use vault_telegram::Telegram;
use vault_testkit::{FakeServer, FakeTelegram, Faults};

fn binding() -> Binding {
    Binding {
        vault_id: Uuid::from_u128(1),
        chat_id: ChatId::new(-100).unwrap(),
        owner_id: UserId::new(42).unwrap(),
    }
}

async fn setup() -> (FakeServer, SyncEngine<FakeTelegram>) {
    let b = binding();
    let server = FakeServer::new(b.chat_id, b.owner_id);
    let transport = server.client().unwrap();
    transport
        .send_text(
            b.chat_id,
            encode_text(&Record::Init(VaultInit {
                vault_id: b.vault_id,
                owner_telegram_user_id: b.owner_id,
                created_by: "kiyora".into(),
                created_at_utc: "2026-10-21T00:00:00Z".into(),
            }))
            .unwrap(),
            &CancellationToken::new(),
        )
        .await
        .unwrap();
    let mut writer = SyncEngine::new(
        server.client().unwrap(),
        Database::memory(b).unwrap(),
        "writer".into(),
    );
    writer.initialize(&CancellationToken::new()).await.unwrap();
    (server, writer)
}

#[tokio::test]
async fn queued_metadata_survives_restart_and_remote_version_conflict_is_not_rebased() {
    let (server, mut writer) = setup().await;
    let cancel = CancellationToken::new();
    let playlist = Uuid::new_v4();
    writer
        .execute(
            Uuid::new_v4(),
            playlist,
            Action::PlaylistCreate {
                title: "original".into(),
            },
            &cancel,
        )
        .await
        .unwrap();
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("offline.sqlite");
    let mut client = SyncEngine::new(
        server.client().unwrap(),
        Database::open(&path, binding()).unwrap(),
        "offline".into(),
    );
    client.sync(&cancel).await.unwrap();
    let expected = client.state().await.unwrap().playlists[&playlist].updated_order;
    let op = Uuid::new_v4();
    let action = Action::PlaylistMetadataUpdate {
        patch: PlaylistPatch {
            title: Some("local".into()),
            expected_order: Some(expected),
            ..Default::default()
        },
    };
    server
        .set_faults(Faults {
            offline: true,
            ..Default::default()
        })
        .unwrap();
    let before = server.messages().unwrap().len();
    let saved = client
        .queue_local_edit(op, playlist, action.clone(), &cancel)
        .await
        .unwrap();
    assert_eq!(saved.status, CommandStatus::Created);
    assert_eq!(
        client.reader().pending_local_edits().await.unwrap(),
        vec![saved.clone()]
    );
    assert_eq!(
        client.state().await.unwrap().playlists[&playlist].title,
        "original"
    );
    assert_eq!(server.messages().unwrap().len(), before);
    drop(client);
    let mut client = SyncEngine::new(
        server.client().unwrap(),
        Database::open(&path, binding()).unwrap(),
        "offline".into(),
    );
    assert_eq!(
        client
            .queue_local_edit(op, playlist, action.clone(), &cancel)
            .await
            .unwrap(),
        saved
    );
    assert!(
        client
            .queue_local_edit(
                op,
                playlist,
                Action::PlaylistMetadataUpdate {
                    patch: PlaylistPatch {
                        title: Some("collision".into()),
                        expected_order: Some(expected),
                        ..Default::default()
                    }
                },
                &cancel
            )
            .await
            .is_err()
    );
    server.set_faults(Faults::default()).unwrap();
    writer
        .execute(
            Uuid::new_v4(),
            playlist,
            Action::PlaylistRename {
                title: "remote".into(),
            },
            &cancel,
        )
        .await
        .unwrap();
    client.sync(&cancel).await.unwrap();
    let before = server.messages().unwrap().len();
    client.flush_local_favorites(&cancel).await.unwrap();
    let result = client.command(op).await.unwrap().unwrap();
    assert_eq!(result.status, CommandStatus::RejectedByReducer);
    assert_eq!(
        result.outcome,
        Some(Outcome::Rejected(RejectReason::VersionConflict))
    );
    assert_eq!(result.intent, saved.intent);
    assert!(
        client
            .reader()
            .pending_local_edits()
            .await
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        client.state().await.unwrap().playlists[&playlist].title,
        "remote"
    );
    client.flush_local_favorites(&cancel).await.unwrap();
    assert_eq!(server.messages().unwrap().len(), before + 1);
}

#[tokio::test]
async fn telegram_flood_wait_retries_only_a_proven_unsent_local_edit() {
    let (server, mut writer) = setup().await;
    let cancel = CancellationToken::new();
    let playlist = Uuid::new_v4();
    writer
        .execute(
            Uuid::new_v4(),
            playlist,
            Action::PlaylistCreate {
                title: "original".into(),
            },
            &cancel,
        )
        .await
        .unwrap();
    let before = server.messages().unwrap().len();
    server
        .set_faults(Faults {
            flood_wait_on_send: Some(1),
            ..Default::default()
        })
        .unwrap();
    let op = Uuid::new_v4();
    let expected = writer.state().await.unwrap().playlists[&playlist].updated_order;
    let saved = writer
        .queue_local_edit(
            op,
            playlist,
            Action::PlaylistMetadataUpdate {
                patch: PlaylistPatch {
                    title: Some("after wait".into()),
                    expected_order: Some(expected),
                    ..Default::default()
                },
            },
            &cancel,
        )
        .await
        .unwrap();
    assert_eq!(saved.status, CommandStatus::Created);
    assert_eq!(
        writer.command(op).await.unwrap().unwrap().status,
        CommandStatus::Created
    );
    assert_eq!(server.messages().unwrap().len(), before);

    // Even a manual sync cannot shorten the server's cooldown. No network
    // request is issued while the monotonic deadline is active.
    let reads_before = server.history_calls().unwrap();
    assert!(matches!(
        writer.sync(&cancel).await,
        Err(vault_sync::SyncError::Telegram(
            vault_telegram::TelegramError::RateLimited { .. }
        ))
    ));
    assert_eq!(server.history_calls().unwrap(), reads_before);

    server.set_faults(Faults::default()).unwrap();
    tokio::time::sleep(std::time::Duration::from_millis(1100)).await;
    writer.sync(&cancel).await.unwrap();
    writer.flush_local_favorites(&cancel).await.unwrap();
    assert_eq!(
        writer.command(op).await.unwrap().unwrap().status,
        CommandStatus::Applied
    );
    assert_eq!(
        writer.state().await.unwrap().playlists[&playlist].title,
        "after wait"
    );
    assert_eq!(server.messages().unwrap().len(), before + 1);
    writer.flush_local_favorites(&cancel).await.unwrap();
    assert_eq!(server.messages().unwrap().len(), before + 1);
}
