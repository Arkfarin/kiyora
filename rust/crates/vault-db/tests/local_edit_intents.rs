#![allow(clippy::unwrap_used)]
use uuid::Uuid;
use vault_db::{Binding, CommandStatus, Database, DbError};
use vault_domain::*;
use vault_protocol::Record;

fn apply(db: &mut Database, b: Binding, mid: i64, entity: Uuid, action: Action) {
    db.apply_record(
        MessageId::new(mid).unwrap(),
        &Record::Event(Box::new(Event {
            vault_id: b.vault_id,
            op_id: Uuid::new_v4(),
            device_id: "remote".into(),
            base_generation: 0,
            entity_id: entity,
            action,
        })),
    )
    .unwrap();
}

#[test]
fn fifo_unknown_blocks_only_same_playlist_and_collision_cannot_ack() {
    let b = Binding {
        vault_id: Uuid::new_v4(),
        chat_id: ChatId::new(-100).unwrap(),
        owner_id: UserId::new(42).unwrap(),
    };
    let mut db = Database::memory(b).unwrap();
    let track = Uuid::new_v4();
    let a = Uuid::new_v4();
    let b_playlist = Uuid::new_v4();
    apply(
        &mut db,
        b,
        1,
        track,
        Action::TrackRegister {
            metadata: Metadata {
                title: "track".into(),
                ..Default::default()
            },
            source: Source {
                source_id: Uuid::new_v4(),
                chat_id: b.chat_id,
                message_id: MessageId::new(1).unwrap(),
                sha256: None,
                size_bytes: None,
            },
        },
    );
    apply(
        &mut db,
        b,
        2,
        a,
        Action::PlaylistCreate { title: "a".into() },
    );
    apply(
        &mut db,
        b,
        3,
        b_playlist,
        Action::PlaylistCreate { title: "b".into() },
    );
    let add = || Action::PlaylistTrackAdd {
        track_id: track,
        entry_id: Uuid::new_v4(),
        after_entry_id: None,
    };
    let first = db
        .enqueue_local_edit(Uuid::new_v4(), a, add(), "local".into())
        .unwrap();
    let second = db
        .enqueue_local_edit(Uuid::new_v4(), a, add(), "local".into())
        .unwrap();
    let independent = db
        .enqueue_local_edit(Uuid::new_v4(), b_playlist, add(), "local".into())
        .unwrap();
    assert_eq!(db.next_local_edit().unwrap(), Some(first.clone()));
    db.transition_command(first.intent.op_id, CommandStatus::Sending, None)
        .unwrap();
    db.mark_interrupted_commands_unknown().unwrap();
    assert_eq!(db.next_local_edit().unwrap(), Some(independent.clone()));
    let mut collision = first.intent.clone();
    collision.device_id = "different".into();
    assert!(matches!(
        db.apply_record(
            MessageId::new(4).unwrap(),
            &Record::Event(Box::new(collision))
        ),
        Err(DbError::CommandCollision)
    ));
    assert_eq!(
        db.command(first.intent.op_id).unwrap().unwrap().status,
        CommandStatus::UnknownOnTimeout
    );
    assert_eq!(db.cursor().unwrap(), 3);
    db.apply_record(
        MessageId::new(4).unwrap(),
        &Record::Event(Box::new(first.intent.clone())),
    )
    .unwrap();
    assert_eq!(db.next_local_edit().unwrap(), Some(second));
    assert_eq!(db.playlist_track_ids(a).unwrap().unwrap(), vec![track]);
}

#[test]
fn versioned_edit_validates_base_and_does_not_invent_revision() {
    let b = Binding {
        vault_id: Uuid::new_v4(),
        chat_id: ChatId::new(-100).unwrap(),
        owner_id: UserId::new(42).unwrap(),
    };
    let mut db = Database::memory(b).unwrap();
    let playlist = Uuid::new_v4();
    apply(
        &mut db,
        b,
        1,
        playlist,
        Action::PlaylistCreate {
            title: "old".into(),
        },
    );
    let action = |order| Action::PlaylistMetadataUpdate {
        patch: PlaylistPatch {
            title: Some("new".into()),
            expected_order: Some(MessageId::new(order).unwrap()),
            ..Default::default()
        },
    };
    assert!(
        db.enqueue_local_edit(Uuid::new_v4(), playlist, action(2), "local".into())
            .is_err()
    );
    let first = db
        .enqueue_local_edit(Uuid::new_v4(), playlist, action(1), "local".into())
        .unwrap();
    assert!(
        db.enqueue_local_edit(Uuid::new_v4(), playlist, action(1), "local".into())
            .is_err()
    );
    assert_eq!(db.pending_local_edits().unwrap(), vec![first]);
    assert_eq!(db.state().unwrap().playlists[&playlist].title, "old");
    assert_eq!(db.cursor().unwrap(), 1);
}
