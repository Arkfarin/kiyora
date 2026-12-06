#![allow(clippy::unwrap_used)]

use sha2::{Digest, Sha256};
use std::io::Read;
use tokio_util::sync::CancellationToken;
use vault_domain::{ChatId, UserId};
use vault_media::{
    CacheManager, DownloadOptions, RemoteStream, STREAM_CHUNK_BYTES, download_to_cache,
};
use vault_telegram::Telegram;
use vault_testkit::FakeServer;

#[tokio::test]
async fn pinned_download_and_playback_share_all_aligned_ranges() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("remote.bin");
    let bytes: Vec<_> = (0..(3 * STREAM_CHUNK_BYTES + 17))
        .map(|i| (i % 251) as u8)
        .collect();
    std::fs::write(&path, &bytes).unwrap();
    let chat = ChatId::new(-100).unwrap();
    let server = FakeServer::new(chat, UserId::new(42).unwrap());
    let telegram = server.client().unwrap();
    let cancel = CancellationToken::new();
    let file = telegram
        .send_document(chat, path, String::new(), &cancel)
        .await
        .unwrap()
        .file
        .unwrap();
    let cache = CacheManager::open(dir.path().join("cache"), 2 * 1024 * 1024).unwrap();
    let stream =
        RemoteStream::new_cached(telegram.clone(), file.clone(), &cache, "shared-pinned").unwrap();
    let mut reader = stream.reader(cancel.clone());
    let playback = tokio::task::spawn_blocking(move || {
        let mut received = Vec::new();
        reader.read_to_end(&mut received).unwrap();
        received
    });
    let lease = download_to_cache(
        &telegram,
        &file,
        &cache,
        DownloadOptions {
            cache_key: "shared-pinned".into(),
            expected_sha256: Some(hex::encode(Sha256::digest(&bytes))),
            pinned: true,
        },
        &cancel,
        &|_, _| {},
    )
    .await
    .unwrap();
    assert_eq!(playback.await.unwrap(), bytes);
    assert_eq!(std::fs::read(&lease.path).unwrap(), bytes);
    assert!(lease.entry.pinned);
    // Three full chunks and a short tail, fetched once each by both consumers.
    assert_eq!(server.download_calls().unwrap(), 4);
    drop(lease);
    assert_eq!(cache.clear_unpinned().unwrap(), 0);
}
