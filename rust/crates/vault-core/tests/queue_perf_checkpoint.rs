//! Manual debug/release benchmark; no audio device or remote account needed.
#![allow(clippy::unwrap_used)]
use sha2::{Digest, Sha256};
use std::time::{Duration, Instant};
use uuid::Uuid;
use vault_core::*;
use vault_db::{Binding, Database, TrackSort};
use vault_domain::{Action, ChatId, Event, MessageId, Metadata, Source, UserId};
use vault_media::{CacheManager, PlaybackInput, PlaybackMetadata, PreparedPlayback};
use vault_protocol::Record;
use vault_security::ProfileStore;

fn stats(label: &str, mut samples: Vec<Duration>) {
    samples.sort_unstable();
    let n = samples.len();
    let quantile = |p: usize| samples[(n * p).div_ceil(100) - 1].as_secs_f64() * 1000.0;
    println!(
        "{label}: n={n} p50={:.3}ms p95={:.3}ms min={:.3}ms max={:.3}ms",
        quantile(50),
        quantile(95),
        quantile(1),
        quantile(100)
    );
}

#[tokio::test]
#[ignore = "manual benchmark, seeds 100k distinct tracks"]
async fn distinct_queue_checkpoint() {
    let temp = tempfile::tempdir().unwrap();
    let backend = Backend::new(ProfileStore::at(temp.path()).unwrap(), "missing-tdjson.so");
    let profile = backend.create_profile("Benchmark".into()).unwrap();
    backend.switch_profile(profile.profile_id).await.unwrap();
    backend.shutdown().await.unwrap();
    let directory = temp
        .path()
        .join("profiles")
        .join(profile.profile_id.to_string());
    let binding = Binding {
        vault_id: Uuid::from_u128(1_000_001),
        owner_id: UserId::new(42).unwrap(),
        chat_id: ChatId::new(-100).unwrap(),
    };
    let config_path = directory.join("backend.json");
    let mut config: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&config_path).unwrap()).unwrap();
    config["binding"] = serde_json::to_value(binding).unwrap();
    std::fs::write(config_path, serde_json::to_vec(&config).unwrap()).unwrap();
    let start = Instant::now();
    let ids: Vec<_> = (1..=100_000).map(Uuid::from_u128).collect();
    if let Some(path) = std::env::var_os("KIYORA_BENCH_DB") {
        // Optional self-contained checkpoint from paired_100k_ids. Never
        // measure or mutate a real profile; copy only into the temp fixture.
        std::fs::copy(path, directory.join("vault.sqlite")).unwrap();
        let db = Database::open(directory.join("vault.sqlite"), binding).unwrap();
        assert_eq!(
            db.filtered_library_ids(None, None, TrackSort::Title)
                .unwrap(),
            ids
        );
        drop(db);
    } else {
        let records: Vec<_> = ids
            .iter()
            .enumerate()
            .map(|(i, &id)| {
                (
                    MessageId::new(i as i64 + 1).unwrap(),
                    Record::Event(Box::new(Event {
                        vault_id: binding.vault_id,
                        op_id: Uuid::from_u128(200_000 + i as u128),
                        device_id: "perf".into(),
                        base_generation: 0,
                        entity_id: id,
                        action: Action::TrackRegister {
                            metadata: Metadata {
                                title: format!("Track {i:06}"),
                                performer: "Artist".into(),
                                album: if i < 10_000 {
                                    "Subset".into()
                                } else {
                                    "Remainder".into()
                                },
                                duration_ms: 1000,
                                ..Default::default()
                            },
                            source: Source {
                                source_id: Uuid::from_u128(400_000 + i as u128),
                                chat_id: binding.chat_id,
                                message_id: MessageId::new(1_000_000 + i as i64).unwrap(),
                                sha256: None,
                                size_bytes: None,
                            },
                        },
                    })),
                )
            })
            .collect();
        let mut db = Database::open(directory.join("vault.sqlite"), binding).unwrap();
        db.apply_records(&records).unwrap();
        drop(records);
        drop(db);
    }
    println!("seed 100k: {:?}", start.elapsed());
    let session = backend
        .switch_profile(profile.profile_id)
        .await
        .unwrap()
        .context
        .session_id;
    let reader = backend.local_reader(session).await.unwrap();
    for (n, query) in [(10_000, Some("Subset".to_owned())), (100_000, None)] {
        let mut sqlite = vec![];
        let mut context = vec![];
        let mut strict = vec![];
        for i in 0..11 {
            let t = Instant::now();
            let got = reader
                .filtered_library_ids(query.clone(), None, TrackSort::Title)
                .await
                .unwrap();
            let dt = t.elapsed();
            assert_eq!(got, ids[..n]);
            if i > 0 {
                sqlite.push(dt);
            }
            let t = Instant::now();
            let q = backend
                .queue_library(
                    session,
                    query.clone(),
                    false,
                    TrackSort::Title,
                    Some(ids[n / 2]),
                    false,
                )
                .await
                .unwrap();
            let dt = t.elapsed();
            assert_eq!(q.total, n);
            assert_eq!(q.position, Some(n / 2));
            if i > 0 {
                context.push(dt);
            }
            let cloned = ids[..n].to_vec();
            let t = Instant::now();
            let q = backend
                .set_queue(session, cloned, (n / 2) as u32, false)
                .await
                .unwrap();
            let dt = t.elapsed();
            assert_eq!(q.total, n);
            if i > 0 {
                strict.push(dt);
            }
        }
        stats(&format!("{n} SQLite IDs"), sqlite);
        stats(&format!("{n} full context queue"), context);
        stats(&format!("{n} strict set queue"), strict);
        let mut next = vec![];
        let mut prev = vec![];
        for i in 0..101 {
            for (action, pos, samples) in [
                (PlaybackAction::Next, n / 2 + 1, &mut next),
                (PlaybackAction::Previous, n / 2, &mut prev),
            ] {
                let t = Instant::now();
                let result = backend.control_playback(session, action).await;
                let dt = t.elapsed();
                assert_eq!(result.unwrap_err().code, ErrorCode::MediaUnavailable);
                assert_eq!(
                    backend
                        .playback_queue(session, 0, 1)
                        .await
                        .unwrap()
                        .info
                        .position,
                    Some(pos)
                );
                if i > 0 {
                    samples.push(dt);
                }
            }
        }
        stats(&format!("{n} Next incl unavailable-media lookup"), next);
        stats(&format!("{n} Previous incl unavailable-media lookup"), prev);
    }
    backend.shutdown().await.unwrap();
}

#[test]
#[ignore = "manual cached decoder readiness benchmark, no output device"]
fn cached_pcm_readiness_checkpoint() {
    let temp = tempfile::tempdir().unwrap();
    let cache = CacheManager::open(temp.path().join("cache"), 10_000_000).unwrap();
    let mut wav = Vec::new();
    let samples = 48_000u32;
    let bytes = samples * 2;
    wav.extend(b"RIFF");
    wav.extend((36 + bytes).to_le_bytes());
    wav.extend(b"WAVEfmt ");
    wav.extend(16u32.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(1u16.to_le_bytes());
    wav.extend(48_000u32.to_le_bytes());
    wav.extend(96_000u32.to_le_bytes());
    wav.extend(2u16.to_le_bytes());
    wav.extend(16u16.to_le_bytes());
    wav.extend(b"data");
    wav.extend(bytes.to_le_bytes());
    for i in 0..samples {
        wav.extend(((i % 1000) as i16 - 500).to_le_bytes());
    }
    let path = temp.path().join("tone.wav");
    std::fs::write(&path, &wav).unwrap();
    drop(
        cache
            .insert(
                "tone".into(),
                &path,
                &hex::encode(Sha256::digest(&wav)),
                true,
            )
            .unwrap(),
    );
    let mut times = vec![];
    for i in 0..51 {
        let t = Instant::now();
        let lease = cache.acquire_for_playback("tone").unwrap().unwrap();
        let prepared = PreparedPlayback::start(
            PlaybackMetadata {
                track_id: Uuid::from_u128(1),
                title: "Tone".into(),
                performer: String::new(),
                duration_ms: 1000,
            },
            PlaybackInput::Cached(lease),
            0,
        )
        .unwrap();
        while !prepared.is_ready() {
            assert!(prepared.failure().is_none());
            assert!(t.elapsed() < Duration::from_secs(5));
            std::thread::sleep(Duration::from_micros(100));
        }
        let dt = t.elapsed();
        drop(prepared);
        if i > 0 {
            times.push(dt);
        }
    }
    stats("cached WAV acquire + decoder ready (not output PCM)", times);
}
