#![allow(clippy::unwrap_used)]

use uuid::Uuid;
use vault_core::{Backend, ErrorCode};
use vault_db::{UserLyrics, UserLyricsStore};
use vault_security::ProfileStore;

#[tokio::test]
async fn lyrics_io_pins_active_profile_and_rejects_stale_session() {
    let dir = tempfile::tempdir().unwrap();
    let backend = Backend::new(ProfileStore::at(dir.path()).unwrap(), "missing-tdjson.so");
    let personal = backend.create_profile("Personal".into()).unwrap();
    let work = backend.create_profile("Work".into()).unwrap();
    let track = Uuid::new_v4();
    let first = backend.switch_profile(personal.profile_id).await.unwrap();
    backend
        .user_lyrics_io(first.context.session_id, move |path| {
            let mut store = UserLyricsStore::open(path)?;
            store.put(&UserLyrics {
                track_id: track,
                format: "lrc".into(),
                text: "[00:02.00]My correction".into(),
                source: "Ваш текст".into(),
                fetched_at_ms: 1,
                offset_ms: 450,
                source_url: None,
                attribution: None,
                license: None,
            })?;
            Ok(())
        })
        .await
        .unwrap();
    let second = backend.switch_profile(work.profile_id).await.unwrap();
    assert_eq!(
        backend
            .user_lyrics_io(first.context.session_id, move |_| Ok(()))
            .await
            .unwrap_err()
            .code,
        ErrorCode::Conflict
    );
    let work_lyrics = backend
        .user_lyrics_io(second.context.session_id, move |path| {
            UserLyricsStore::open(path)?.read(track).map_err(Into::into)
        })
        .await
        .unwrap();
    assert!(work_lyrics.is_none());
    let restored = backend.switch_profile(personal.profile_id).await.unwrap();
    let personal_lyrics = backend
        .user_lyrics_io(restored.context.session_id, move |path| {
            UserLyricsStore::open(path)?.read(track).map_err(Into::into)
        })
        .await
        .unwrap()
        .unwrap();
    assert_eq!(personal_lyrics.text, "[00:02.00]My correction");
    assert_eq!(personal_lyrics.offset_ms, 450);
    backend.delete_profile(personal.profile_id).await.unwrap();
    assert!(
        !dir.path()
            .join("profiles")
            .join(personal.profile_id.to_string())
            .exists()
    );
    assert!(
        dir.path()
            .join("profiles")
            .join(work.profile_id.to_string())
            .exists()
    );
    backend.shutdown().await.unwrap();
}
