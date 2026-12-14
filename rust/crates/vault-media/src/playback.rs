use crate::{
    CacheLease, EqualizerConfig, MAX_SLEEP_TIMER, MediaError, PlaybackInput, SleepTimerState,
    pcm::{
        AudioEffects, BOUNDARY_ADOPTED, BOUNDARY_CANCELLED, BoundarySlot, BoundaryToken,
        MAX_CROSSFADE_MS, PcmController, PcmSequence, PcmSource,
    },
    sleep_timer::SleepTimer,
};
use serde::{Deserialize, Serialize};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::{fs::File, io::BufReader, path::Path};
use tokio::sync::watch;
use uuid::Uuid;

#[derive(Debug, thiserror::Error)]
pub enum PlaybackError {
    #[error("no usable system audio output device is available")]
    DeviceUnavailable,
    #[error("audio decoder rejected the selected file")]
    Decode,
    #[error("audio seek is unsupported or outside the stream")]
    Seek,
    #[error("playback worker is not available")]
    Closed,
    #[error(transparent)]
    Media(#[from] MediaError),
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum PlaybackState {
    Idle,
    Ended {
        track_id: Uuid,
        playback_id: Uuid,
    },
    Buffering {
        track_id: Uuid,
        position_ms: u64,
        duration_ms: u64,
    },
    Playing {
        track_id: Uuid,
        position_ms: u64,
        duration_ms: u64,
    },
    Paused {
        track_id: Uuid,
        position_ms: u64,
        duration_ms: u64,
    },
    Failed {
        track_id: Option<Uuid>,
        code: String,
    },
}

fn state_track_id(state: &PlaybackState) -> Option<Uuid> {
    match state {
        PlaybackState::Idle => None,
        PlaybackState::Ended { track_id, .. }
        | PlaybackState::Buffering { track_id, .. }
        | PlaybackState::Playing { track_id, .. }
        | PlaybackState::Paused { track_id, .. } => Some(*track_id),
        PlaybackState::Failed { track_id, .. } => *track_id,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PlaybackMetadata {
    pub track_id: Uuid,
    pub title: String,
    pub performer: String,
    pub duration_ms: u64,
}

/// A decoder primed off the audio callback. Ownership is transferred to the
/// engine when the queue commits to this track; dropping an unused candidate
/// cancels its decoder and releases its input lease asynchronously.
pub struct PreparedPlayback {
    metadata: PlaybackMetadata,
    controller: PcmController,
    source: PcmSource,
}
impl PreparedPlayback {
    pub fn start(
        metadata: PlaybackMetadata,
        input: PlaybackInput,
        position_ms: u64,
    ) -> Result<Self, PlaybackError> {
        let (controller, source) =
            PcmController::start_at(input, metadata.duration_ms, position_ms)?;
        Ok(Self {
            metadata,
            controller,
            source,
        })
    }
    pub fn is_ready(&self) -> bool {
        self.controller.ready()
    }
    pub fn failure(&self) -> Option<&'static str> {
        self.controller.failure()
    }
    pub fn track_id(&self) -> Uuid {
        self.metadata.track_id
    }
}

/// One occurrence-to-occurrence authorization. The queue owner must cancel
/// before changing its navigation fence; a failed cancellation means that
/// the successor has already been adopted and must first be reconciled.
#[derive(Clone)]
pub struct GaplessTransition {
    playback_id: Uuid,
    token: BoundaryToken,
}

impl GaplessTransition {
    pub fn playback_id(&self) -> Uuid {
        self.playback_id
    }

    pub fn cancel(&self) -> bool {
        self.token.cancel()
    }

    pub fn is_adopted(&self) -> bool {
        self.token.state.load(Ordering::Acquire) == BOUNDARY_ADOPTED
    }

    pub fn is_cancelled(&self) -> bool {
        self.token.state.load(Ordering::Acquire) == BOUNDARY_CANCELLED
    }
}

struct ArmRequest {
    predecessor: Uuid,
    seek_revision: u64,
    transition: GaplessTransition,
    prepared: Option<PreparedPlayback>,
}

impl Drop for ArmRequest {
    fn drop(&mut self) {
        // A queued command rejected or dropped before transferring its
        // decoder cannot leave a permanently pending authorization.
        if self.prepared.is_some() {
            self.transition.cancel();
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod prepared_tests {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::time::{Duration, Instant};

    fn prepare_tone(cache: &crate::CacheManager, root: &Path, sample: i16) -> PreparedPlayback {
        let frames = 480usize;
        let mut bytes = Vec::new();
        bytes.extend(b"RIFF");
        bytes.extend((36 + frames as u32 * 2).to_le_bytes());
        bytes.extend(b"WAVEfmt ");
        bytes.extend(16u32.to_le_bytes());
        bytes.extend(1u16.to_le_bytes());
        bytes.extend(1u16.to_le_bytes());
        bytes.extend(48_000u32.to_le_bytes());
        bytes.extend(96_000u32.to_le_bytes());
        bytes.extend(2u16.to_le_bytes());
        bytes.extend(16u16.to_le_bytes());
        bytes.extend(b"data");
        bytes.extend((frames as u32 * 2).to_le_bytes());
        for _ in 0..frames {
            bytes.extend(sample.to_le_bytes());
        }
        let path = root.join(format!("{sample}.wav"));
        std::fs::write(&path, &bytes).unwrap();
        let lease = cache
            .insert(
                sample.to_string(),
                &path,
                &hex::encode(Sha256::digest(&bytes)),
                false,
            )
            .unwrap();
        PreparedPlayback::start(
            PlaybackMetadata {
                track_id: Uuid::new_v4(),
                title: String::new(),
                performer: String::new(),
                duration_ms: 10,
            },
            PlaybackInput::Cached(lease),
            0,
        )
        .unwrap()
    }

    fn wait_ready(prepared: &PreparedPlayback) {
        let deadline = Instant::now() + Duration::from_secs(3);
        while !prepared.is_ready() {
            assert_eq!(prepared.failure(), None);
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    #[test]
    fn sleep_timer_control_cancel_replace_seek_and_occurrence_fences() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        for mode in 0..5 {
            let first = prepare_tone(&cache, root.path(), 8192 + mode);
            wait_ready(&first);
            let slot = Arc::new(BoundarySlot::default());
            let id = Uuid::new_v4();
            let (updates, state) = watch::channel(SleepTimerState::default());
            let mut control = TimerControl::new(updates);
            control.replace_current(Some((id, slot.clone())));
            control.set_end(Some(id)).unwrap();
            let mut sequence = PcmSequence::dynamic(first.source, slot.clone());
            let expected = f32::from(8192 + mode) / 32768.0;
            for _ in 0..960 {
                assert_eq!(sequence.next(), Some(expected));
            }
            assert_eq!(sequence.next(), Some(0.0));
            assert!(slot.sleep_held());
            assert!(state.borrow().active);
            match mode {
                0 => {
                    control.cancel();
                    assert!(!slot.sleep_held());
                    assert!(!control.tick(Instant::now()));
                    assert_eq!(*state.borrow(), SleepTimerState::default());
                }
                1 => {
                    control.set_timed(Duration::from_secs(60));
                    assert!(!slot.sleep_held());
                    assert!(!control.tick(Instant::now()));
                    assert!(state.borrow().active);
                    assert!(!state.borrow().end_of_track);
                }
                2 => {
                    // Explicit navigation invalidates the old occurrence before
                    // the replacement decoder has finished resolving.
                    control.cancel_end();
                    let replacement = Uuid::new_v4();
                    control.replace_current(Some((replacement, Arc::new(BoundarySlot::default()))));
                    assert!(control.set_end(Some(id)).is_err());
                    assert!(!control.tick(Instant::now()));
                    assert!(!slot.sleep_held());
                }
                3 => {
                    // Profile/engine teardown cannot carry an old timer into
                    // a later occurrence.
                    control.cancel();
                    control.replace_current(None);
                    assert!(control.set_end(Some(id)).is_err());
                    assert!(!control.tick(Instant::now()));
                    assert!(!slot.sleep_held());
                }
                _ => {
                    // Seek before the worker acknowledges EOF. It retains the
                    // same timer, but must not pause for the old PCM epoch.
                    control.seek(&first.controller, 0).unwrap();
                    assert!(!control.tick(Instant::now()));
                    assert!(state.borrow().active);
                    assert!(state.borrow().end_of_track);
                    let deadline = Instant::now() + Duration::from_secs(3);
                    let mut heard = 0;
                    while heard < 960 {
                        assert!(Instant::now() < deadline);
                        if sequence.next() == Some(expected) {
                            heard += 1;
                        } else {
                            std::thread::yield_now();
                        }
                    }
                    assert_eq!(sequence.next(), Some(0.0));
                    assert!(control.tick(Instant::now()));
                    assert!(state.borrow().expired);
                    assert!(!state.borrow().active);
                    assert!(!control.tick(Instant::now()));
                    control.release_hold();
                    assert_eq!(*state.borrow(), SleepTimerState::default());
                }
            }
            // No successor: releasing a hold must allow real EOF, not an
            // endless silent source or another synthetic track.
            assert_eq!(sequence.next(), Some(0.0));
            assert_eq!(sequence.next(), None);
        }
    }

    #[test]
    fn prepared_sources_retain_first_sample_and_exact_frame_boundary() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let first = prepare_tone(&cache, root.path(), 8192);
        let next = prepare_tone(&cache, root.path(), -8192);
        wait_ready(&first);
        wait_ready(&next);
        assert_eq!(first.controller.position_ms(), 0);
        assert_eq!(next.controller.position_ms(), 0);
        let fence = Arc::new(std::sync::atomic::AtomicU8::new(
            crate::pcm::BOUNDARY_PENDING,
        ));
        let samples: Vec<_> =
            PcmSequence::new(first.source, Some((next.source, fence.clone()))).collect();
        assert_eq!(samples.len(), 1920);
        assert!(samples[..960].iter().all(|s| *s == 0.25));
        assert!(samples[960..].iter().all(|s| *s == -0.25));
        assert_eq!(first.controller.underruns(), 0);
        assert_eq!(next.controller.underruns(), 0);
        assert_eq!(fence.load(Ordering::Acquire), crate::pcm::BOUNDARY_ADOPTED);
        assert_eq!(first.controller.listened_ms(), 10);
        assert_eq!(next.controller.listened_ms(), 10);
    }

    #[test]
    fn cancelled_boundary_does_not_consume_duplicate_occurrence() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let first = prepare_tone(&cache, root.path(), 8192);
        let mut next = prepare_tone(&cache, root.path(), -8192);
        next.metadata.track_id = first.metadata.track_id;
        wait_ready(&first);
        wait_ready(&next);
        let fence = Arc::new(std::sync::atomic::AtomicU8::new(
            crate::pcm::BOUNDARY_PENDING,
        ));
        let mut sequence = PcmSequence::new(first.source, Some((next.source, fence.clone())));
        assert_eq!(sequence.next(), Some(0.25));
        assert!(
            fence
                .compare_exchange(
                    crate::pcm::BOUNDARY_PENDING,
                    crate::pcm::BOUNDARY_CANCELLED,
                    Ordering::AcqRel,
                    Ordering::Acquire
                )
                .is_ok()
        );
        let tail: Vec<_> = sequence.collect();
        assert_eq!(tail.len(), 959);
        assert!(tail.iter().all(|s| *s == 0.25));
        assert_eq!(next.controller.listened_ms(), 0);
        assert_eq!(next.controller.position_ms(), 0);
    }

    #[test]
    fn cancellation_after_last_frame_still_prevents_successor_adoption() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let first = prepare_tone(&cache, root.path(), 8192);
        let mut next = prepare_tone(&cache, root.path(), -8192);
        next.metadata.track_id = first.metadata.track_id;
        wait_ready(&first);
        wait_ready(&next);
        let fence = Arc::new(std::sync::atomic::AtomicU8::new(
            crate::pcm::BOUNDARY_PENDING,
        ));
        let mut sequence = PcmSequence::new(first.source, Some((next.source, fence.clone())));
        for _ in 0..960 {
            assert_eq!(sequence.next(), Some(0.25));
        }
        assert_eq!(first.controller.listened_ms(), 10);
        // The final audible frame has left the source, but the queue can
        // still invalidate the occurrence until the adoption CAS wins.
        assert!(
            fence
                .compare_exchange(
                    crate::pcm::BOUNDARY_PENDING,
                    crate::pcm::BOUNDARY_CANCELLED,
                    Ordering::AcqRel,
                    Ordering::Acquire
                )
                .is_ok()
        );
        assert_eq!(sequence.next(), None);
        assert_eq!(next.controller.listened_ms(), 0);
        assert_eq!(next.controller.position_ms(), 0);
    }

    #[test]
    fn dynamically_attached_successors_reconcile_each_occurrence_on_one_sequence() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let first = prepare_tone(&cache, root.path(), 8192);
        let mut second = prepare_tone(&cache, root.path(), -8192);
        let mut third = prepare_tone(&cache, root.path(), 16384);
        second.metadata.track_id = first.metadata.track_id;
        third.metadata.track_id = first.metadata.track_id;
        for candidate in [&first, &second, &third] {
            wait_ready(candidate);
        }
        let track = first.metadata.track_id;
        let first_id = Uuid::new_v4();
        let mut slot = Some(Arc::new(BoundarySlot::default()));
        let mut sequence = PcmSequence::dynamic(first.source, slot.as_ref().unwrap().clone());
        let mut active = Some((track, first.controller, 10, first_id));
        let mut retired = None;
        let mut reporter = ListeningReporter {
            sender: Arc::new(std::sync::OnceLock::new()),
            reported: None,
        };
        let mut platform = None;
        assert_eq!(sequence.next(), Some(0.25));
        let arm = |candidate: PreparedPlayback, slot: &Arc<BoundarySlot>| {
            let transition = GaplessTransition {
                playback_id: Uuid::new_v4(),
                token: BoundaryToken::new(),
            };
            let next_slot = Arc::new(BoundarySlot::default());
            assert!(slot.attach(
                candidate.source,
                0,
                transition.token.clone(),
                next_slot.clone()
            ));
            ArmedPlayback {
                transition,
                metadata: candidate.metadata,
                controller: candidate.controller,
                slot: next_slot,
            }
        };
        let next = arm(second, slot.as_ref().unwrap());
        let second_id = next.transition.playback_id();
        let second_transition = next.transition.clone();
        let mut armed = Some(next);
        for _ in 1..960 {
            assert_eq!(sequence.next(), Some(0.25));
        }
        assert_eq!(sequence.next(), Some(-0.25));
        assert!(!second_transition.cancel(), "adoption won the CAS");
        assert!(
            reconcile_boundary(
                &mut active,
                &mut slot,
                &mut armed,
                &mut retired,
                &mut reporter,
                &mut platform,
                false
            )
            .unwrap()
        );
        assert_eq!(active.as_ref().unwrap().3, second_id);
        assert_eq!(retired.as_ref().unwrap()._active.1.listened_ms(), 10);
        assert!(
            !reconcile_boundary(
                &mut active,
                &mut slot,
                &mut armed,
                &mut retired,
                &mut reporter,
                &mut platform,
                false
            )
            .unwrap()
        );
        assert!(retired.is_none());
        let next = arm(third, slot.as_ref().unwrap());
        let third_id = next.transition.playback_id();
        armed = Some(next);
        for _ in 1..960 {
            assert_eq!(sequence.next(), Some(-0.25));
        }
        assert_eq!(sequence.next(), Some(0.5));
        assert!(
            reconcile_boundary(
                &mut active,
                &mut slot,
                &mut armed,
                &mut retired,
                &mut reporter,
                &mut platform,
                false
            )
            .unwrap()
        );
        assert_eq!(active.as_ref().unwrap().3, third_id);
        assert_ne!(first_id, second_id);
        assert_ne!(second_id, third_id);
        assert_eq!(retired.as_ref().unwrap()._active.1.listened_ms(), 10);
        for _ in 1..960 {
            assert_eq!(sequence.next(), Some(0.5));
        }
        assert_eq!(sequence.next(), None);
        assert_eq!(active.as_ref().unwrap().1.listened_ms(), 10);
    }

    #[test]
    fn chained_crossfade_reconciles_retained_occurrences_in_order() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let first = prepare_tone(&cache, root.path(), 8192);
        let mut second = prepare_tone(&cache, root.path(), -8192);
        let mut third = prepare_tone(&cache, root.path(), 16384);
        // Repeated track IDs must not confuse occurrence ownership.
        second.metadata.track_id = first.metadata.track_id;
        third.metadata.track_id = first.metadata.track_id;
        for candidate in [&first, &second, &third] {
            wait_ready(candidate);
        }
        let first_id = Uuid::new_v4();
        let mut slot = Some(Arc::new(BoundarySlot::default()));
        let effects = Arc::new(AudioEffects::default());
        effects.set(4, false);
        let mut seq =
            PcmSequence::with_effects(first.source, slot.as_ref().unwrap().clone(), effects);
        let mut active = Some((first.metadata.track_id, first.controller, 10, first_id));
        let mut retired = None;
        let mut platform = None;
        let mut reporter = ListeningReporter {
            sender: Arc::new(std::sync::OnceLock::new()),
            reported: None,
        };
        let arm = |candidate: PreparedPlayback, slot: &Arc<BoundarySlot>| {
            let transition = GaplessTransition {
                playback_id: Uuid::new_v4(),
                token: BoundaryToken::new(),
            };
            let next_slot = Arc::new(BoundarySlot::default());
            assert!(slot.attach(
                candidate.source,
                0,
                transition.token.clone(),
                next_slot.clone()
            ));
            ArmedPlayback {
                transition,
                metadata: candidate.metadata,
                controller: candidate.controller,
                slot: next_slot,
            }
        };
        let next = arm(second, slot.as_ref().unwrap());
        let second_transition = next.transition.clone();
        let mut armed = Some(next);
        // 480 frames, with a 192-frame overlap starting at frame 288.
        for _ in 0..(288 * 2) {
            assert_eq!(seq.next(), Some(0.25));
        }
        assert_eq!(seq.next(), Some(0.25));
        assert!(second_transition.is_adopted());
        assert!(!second_transition.token.switched.load(Ordering::Acquire));
        assert!(
            reconcile_boundary(
                &mut active,
                &mut slot,
                &mut armed,
                &mut retired,
                &mut reporter,
                &mut platform,
                false
            )
            .unwrap()
        );
        assert_eq!(active.as_ref().unwrap().3, second_transition.playback_id());
        assert_eq!(retired.as_ref().unwrap()._active.3, first_id);
        assert_eq!(cache.clear_unpinned().unwrap(), 0);
        // Stage a third occurrence while the first outgoing lease is retained.
        let next = arm(third, slot.as_ref().unwrap());
        let third_transition = next.transition.clone();
        armed = Some(next);
        for i in 1..192 * 2 {
            let alpha = (i / 2) as f32 / 191.0;
            assert_eq!(seq.next(), Some(0.25 * (1.0 - alpha) - 0.25 * alpha));
        }
        assert!(second_transition.token.switched.load(Ordering::Acquire));
        assert!(!third_transition.is_adopted());
        assert_eq!(retired.as_ref().unwrap()._active.1.listened_ms(), 10);
        for _ in 0..96 * 2 {
            assert_eq!(seq.next(), Some(-0.25));
        }
        assert_eq!(seq.next(), Some(-0.25));
        assert!(third_transition.is_adopted());
        assert!(!third_transition.token.switched.load(Ordering::Acquire));
        // Reconciliation may first observe both completion and the new CAS
        // together. Only the second outgoing occurrence may remain retained.
        assert!(
            reconcile_boundary(
                &mut active,
                &mut slot,
                &mut armed,
                &mut retired,
                &mut reporter,
                &mut platform,
                false
            )
            .unwrap()
        );
        assert_eq!(active.as_ref().unwrap().3, third_transition.playback_id());
        assert_eq!(
            retired.as_ref().unwrap()._active.3,
            second_transition.playback_id()
        );
        for i in 1..192 * 2 {
            let alpha = (i / 2) as f32 / 191.0;
            assert_eq!(seq.next(), Some(-0.25 * (1.0 - alpha) + 0.5 * alpha));
        }
        assert!(third_transition.token.switched.load(Ordering::Acquire));
        assert_eq!(retired.as_ref().unwrap()._active.1.listened_ms(), 10);
        assert!(
            !reconcile_boundary(
                &mut active,
                &mut slot,
                &mut armed,
                &mut retired,
                &mut reporter,
                &mut platform,
                false
            )
            .unwrap()
        );
        assert!(retired.is_none());
        for _ in 0..288 * 2 {
            assert_eq!(seq.next(), Some(0.5));
        }
        assert_eq!(seq.next(), None);
        assert_eq!(active.as_ref().unwrap().1.listened_ms(), 10);
    }

    #[test]
    fn required_native_handoff_never_reacquires_focus_and_propagates_denial() {
        struct Native {
            calls: Arc<Mutex<Vec<&'static str>>>,
            allow: bool,
        }
        impl PlatformPlaybackSession for Native {
            fn prepare(&mut self, _: &PlaybackMetadata) -> Result<(), PlaybackError> {
                self.calls.lock().unwrap().push("prepare");
                Ok(())
            }
            fn supports_gapless_handoff(&self) -> bool {
                true
            }
            fn handoff_metadata(&mut self, _: &PlaybackMetadata) -> Result<(), PlaybackError> {
                self.calls.lock().unwrap().push("handoff");
                if self.allow {
                    Ok(())
                } else {
                    Err(PlaybackError::DeviceUnavailable)
                }
            }
            fn pause(&mut self) -> Result<(), PlaybackError> {
                Ok(())
            }
            fn resume(&mut self) -> Result<(), PlaybackError> {
                Ok(())
            }
            fn update(&mut self, _: &PlaybackState) -> Result<(), PlaybackError> {
                Ok(())
            }
            fn stop(&mut self) {}
        }
        for allow in [true, false] {
            let root = tempfile::tempdir().unwrap();
            let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
            let first = prepare_tone(&cache, root.path(), 8192);
            let second = prepare_tone(&cache, root.path(), -8192);
            wait_ready(&first);
            wait_ready(&second);
            let mut slot = Some(Arc::new(BoundarySlot::default()));
            let mut sequence = PcmSequence::dynamic(first.source, slot.as_ref().unwrap().clone());
            let mut active = Some((
                first.metadata.track_id,
                first.controller,
                10,
                Uuid::new_v4(),
            ));
            let transition = GaplessTransition {
                playback_id: Uuid::new_v4(),
                token: BoundaryToken::new(),
            };
            let next_slot = Arc::new(BoundarySlot::default());
            assert!(slot.as_ref().unwrap().attach(
                second.source,
                0,
                transition.token.clone(),
                next_slot.clone()
            ));
            let mut armed = Some(ArmedPlayback {
                transition: transition.clone(),
                metadata: second.metadata,
                controller: second.controller,
                slot: next_slot,
            });
            let mut retired = None;
            let mut reporter = ListeningReporter {
                sender: Arc::new(std::sync::OnceLock::new()),
                reported: None,
            };
            let calls = Arc::new(Mutex::new(Vec::new()));
            let mut platform: Option<Box<dyn PlatformPlaybackSession>> = Some(Box::new(Native {
                calls: calls.clone(),
                allow,
            }));
            for _ in 0..960 {
                assert_eq!(sequence.next(), Some(0.25));
            }
            assert_eq!(sequence.next(), Some(-0.25));
            let result = reconcile_boundary(
                &mut active,
                &mut slot,
                &mut armed,
                &mut retired,
                &mut reporter,
                &mut platform,
                true,
            );
            assert_eq!(result.is_ok(), allow);
            assert_eq!(&*calls.lock().unwrap(), &["handoff"]);
            assert_eq!(active.as_ref().unwrap().3, transition.playback_id());
            if !allow {
                // The worker's rejection path stops the adopted controller,
                // never falls back to prepare or resumes without focus.
                reporter.finish(&mut active);
                assert_eq!(sequence.next(), None);
            }
        }
    }

    #[test]
    fn seek_invalidates_armed_boundary_even_if_successor_is_ready() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let first = prepare_tone(&cache, root.path(), 8192);
        let next = prepare_tone(&cache, root.path(), -8192);
        wait_ready(&first);
        wait_ready(&next);
        let fence = Arc::new(std::sync::atomic::AtomicU8::new(
            crate::pcm::BOUNDARY_PENDING,
        ));
        let sequence = PcmSequence::new(first.source, Some((next.source, fence.clone())));
        first.controller.seek(5).unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        while !first.controller.ready() {
            assert_eq!(first.controller.failure(), None);
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(2));
        }
        let samples: Vec<_> = sequence.take(1921).collect();
        assert!(!samples.is_empty());
        assert!(samples.len() <= 960);
        assert!(samples.iter().all(|s| *s == 0.25));
        assert_eq!(
            fence.load(Ordering::Acquire),
            crate::pcm::BOUNDARY_CANCELLED
        );
        assert_eq!(next.controller.listened_ms(), 0);
    }

    #[test]
    fn decoder_error_does_not_authorize_boundary() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let path = root.path().join("invalid.bin");
        let bytes = b"not an audio stream";
        std::fs::write(&path, bytes).unwrap();
        let lease = cache
            .insert(
                "invalid".into(),
                &path,
                &hex::encode(Sha256::digest(bytes)),
                false,
            )
            .unwrap();
        let first = PreparedPlayback::start(
            PlaybackMetadata {
                track_id: Uuid::new_v4(),
                title: String::new(),
                performer: String::new(),
                duration_ms: 1000,
            },
            PlaybackInput::Cached(lease),
            0,
        )
        .unwrap();
        let next = prepare_tone(&cache, root.path(), -8192);
        wait_ready(&next);
        let deadline = Instant::now() + Duration::from_secs(3);
        while first.failure().is_none() {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(2));
        }
        let fence = Arc::new(std::sync::atomic::AtomicU8::new(
            crate::pcm::BOUNDARY_PENDING,
        ));
        let mut sequence = PcmSequence::new(first.source, Some((next.source, fence.clone())));
        assert_eq!(sequence.next(), None);
        assert_eq!(
            fence.load(Ordering::Acquire),
            crate::pcm::BOUNDARY_CANCELLED
        );
        assert_eq!(next.controller.listened_ms(), 0);
    }

    #[test]
    fn discarded_candidate_releases_lease_without_consuming_pcm() {
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let old = prepare_tone(&cache, root.path(), 8192);
        wait_ready(&old);
        let mut next = prepare_tone(&cache, root.path(), -8192);
        drop(old);
        let deadline = Instant::now() + Duration::from_secs(3);
        while cache.clear_unpinned().unwrap() == 0 {
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(5));
        }
        wait_ready(&next);
        assert_eq!(next.controller.position_ms(), 0);
        assert_eq!(next.source.next(), Some(-0.25));
    }
}

/// Native OS integration. All methods run on the playback worker and must have
/// bounded waits. Android connects only after the application initializes its JNI context.
pub trait PlaybackPlatform: Send + Sync {
    fn connect(
        &self,
        controls: PlaybackControls,
    ) -> Result<Box<dyn PlatformPlaybackSession>, PlaybackError>;
}

/// Owns one media-session registration. Implementations release registration on
/// Drop and fence late callbacks from previously closed player instances.
pub trait PlatformPlaybackSession: Send {
    fn prepare(&mut self, metadata: &PlaybackMetadata) -> Result<(), PlaybackError>;
    fn supports_gapless_handoff(&self) -> bool {
        false
    }
    /// Update an already authorized session; never request fresh focus.
    fn handoff_metadata(&mut self, _metadata: &PlaybackMetadata) -> Result<(), PlaybackError> {
        Err(PlaybackError::DeviceUnavailable)
    }
    fn pause(&mut self) -> Result<(), PlaybackError>;
    fn resume(&mut self) -> Result<(), PlaybackError>;
    fn update(&mut self, state: &PlaybackState) -> Result<(), PlaybackError>;
    fn stop(&mut self);
    /// Optional bounded thumbnail; callers fence late completion by track.
    fn artwork(&mut self, _track_id: Uuid, _bytes: &[u8]) -> Result<(), PlaybackError> {
        Ok(())
    }
}

fn connect_optional_platform(
    platform: Option<Arc<dyn PlaybackPlatform>>,
    controls: PlaybackControls,
) -> Option<Box<dyn PlatformPlaybackSession>> {
    match platform
        .map(|platform| platform.connect(controls))
        .transpose()
    {
        Ok(session) => session,
        Err(error) => {
            tracing::warn!(?error, "native media session unavailable");
            None
        }
    }
}

/// A broken system media session is disabled, never promoted to an audio
/// playback failure. The caller remains responsible for its actual audio I/O.
fn optional_native_call(
    platform: &mut Option<Box<dyn PlatformPlaybackSession>>,
    operation: impl FnOnce(&mut dyn PlatformPlaybackSession) -> Result<(), PlaybackError>,
) -> bool {
    let failed = platform
        .as_mut()
        .is_some_and(|native| operation(native.as_mut()).is_err());
    if failed {
        if let Some(mut native) = platform.take() {
            native.stop();
        }
        false
    } else {
        true
    }
}

/// Android's native session owns audio-focus authorization. A rejected
/// prepare/resume must leave PCM silent and keep the session available for a
/// later user retry. Desktop MPRIS failures remain optional.
fn transport_authorized(
    platform: &mut Option<Box<dyn PlatformPlaybackSession>>,
    requires_native: bool,
    operation: impl FnOnce(&mut dyn PlatformPlaybackSession) -> Result<(), PlaybackError>,
) -> bool {
    if requires_native {
        platform
            .as_mut()
            .is_some_and(|native| operation(native.as_mut()).is_ok())
    } else {
        optional_native_call(platform, operation)
    }
}

#[derive(Clone)]
pub struct PlaybackControls {
    navigation: Arc<Mutex<tokio::sync::mpsc::Sender<PlaybackNavigation>>>,
    managed_stop: bool,
    commands: std::sync::mpsc::SyncSender<Command>,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlaybackNavigation {
    Next,
    Previous,
    Stop,
}
impl PlaybackControls {
    /// Queue navigation is handled by the owning backend, never by the decoder.
    pub fn next(&self) -> Result<(), PlaybackError> {
        self.navigate(PlaybackNavigation::Next)
    }
    pub fn previous(&self) -> Result<(), PlaybackError> {
        self.navigate(PlaybackNavigation::Previous)
    }

    pub fn pause(&self) -> Result<(), PlaybackError> {
        self.send(Command::Pause)
    }
    pub fn resume(&self) -> Result<(), PlaybackError> {
        self.send(Command::Resume)
    }
    pub fn stop(&self) -> Result<(), PlaybackError> {
        if self.managed_stop {
            // The backend must cancel pending source resolution as well as
            // stop the current decoder. Keep transport commands ordered.
            self.navigate(PlaybackNavigation::Stop)
        } else {
            self.send(Command::Stop)
        }
    }
    pub fn seek(&self, position_ms: u64) -> Result<(), PlaybackError> {
        self.send(Command::Seek(position_ms))
    }
    fn navigate(&self, action: PlaybackNavigation) -> Result<(), PlaybackError> {
        use tokio::sync::mpsc::error::TrySendError;
        let sender = self.navigation.lock().map_err(|_| PlaybackError::Closed)?;
        // Serialize sends so fast Next/Previous clicks cannot fill the final
        // slot reserved for Stop. A full queue already ends in Stop; another
        // Stop is redundant until the receiver consumes it.
        if self.managed_stop && action != PlaybackNavigation::Stop && sender.capacity() <= 1 {
            return Err(PlaybackError::Closed);
        }
        match sender.try_send(action) {
            Ok(()) | Err(TrySendError::Full(PlaybackNavigation::Stop)) => Ok(()),
            Err(_) => Err(PlaybackError::Closed),
        }
    }
    fn send(&self, command: Command) -> Result<(), PlaybackError> {
        self.commands
            .try_send(command)
            .map_err(|_| PlaybackError::Closed)
    }
}

/// Audio-worker sample. Identity and position belong to the same decoder,
/// even when consecutive queue occurrences share a track UUID.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PlaybackProgressSample {
    pub playback_id: Uuid,
    pub track_id: Uuid,
    pub position_ms: u64,
    pub duration_ms: u64,
    /// Total decoded PCM consumed by the mixer, independent of seeks.
    pub listened_ms: u64,
    pub paused: bool,
    pub seek_revision: u64,
}

/// A device-local history occurrence. Emitted once when enough PCM has been
/// consumed, independently of the lossy/coalescing UI state watch channel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct QualifiedListening {
    pub track_id: Uuid,
    pub playback_id: Uuid,
    pub at_ms: u64,
}

type ListeningSender = tokio::sync::mpsc::UnboundedSender<QualifiedListening>;
type ActivePlayback = (Uuid, PcmController, u64, Uuid);

struct ArmedPlayback {
    transition: GaplessTransition,
    metadata: PlaybackMetadata,
    controller: PcmController,
    slot: Arc<BoundarySlot>,
}

struct RetiredPlayback {
    _active: ActivePlayback,
    _slot: Arc<BoundarySlot>,
    already_reported: bool,
    transition: GaplessTransition,
}

fn finish_retired(retired: &mut Option<RetiredPlayback>, reporter: &mut ListeningReporter) {
    if let Some(old) = retired.take() {
        let (track, controller, duration, id) = &old._active;
        if !old.already_reported {
            let mut outgoing = ListeningReporter {
                sender: reporter.sender.clone(),
                reported: None,
            };
            outgoing.report(*track, *id, *duration, controller.listened_ms());
        }
    }
}

fn cancel_armed(armed: &Option<ArmedPlayback>) {
    if let Some(armed) = armed {
        armed.transition.cancel();
    }
}

fn reconcile_boundary(
    active: &mut Option<ActivePlayback>,
    slot: &mut Option<Arc<BoundarySlot>>,
    armed: &mut Option<ArmedPlayback>,
    retired: &mut Option<RetiredPlayback>,
    reporter: &mut ListeningReporter,
    platform: &mut Option<Box<dyn PlatformPlaybackSession>>,
    requires_native: bool,
) -> Result<bool, PlaybackError> {
    if retired
        .as_ref()
        .is_some_and(|old| old.transition.token.switched.load(Ordering::Acquire))
    {
        finish_retired(retired, reporter);
    }
    if armed
        .as_ref()
        .is_some_and(|next| next.transition.is_cancelled())
    {
        *armed = None;
    }
    if !armed
        .as_ref()
        .is_some_and(|next| next.transition.is_adopted())
    {
        return Ok(false);
    }
    // A subsequent overlap can be armed while the previous tail is still
    // playing. Adoption of that successor implies the prior overlap has
    // finished, but the first switched check above may have raced the mixer.
    if let Some(old) = retired.as_ref() {
        if !old.transition.token.switched.load(Ordering::Acquire) {
            return Ok(false);
        }
        finish_retired(retired, reporter);
    }
    let Some(next) = armed.take() else {
        return Ok(false);
    };
    if let (Some(old), Some(old_slot)) = (active.take(), slot.take()) {
        let already_reported = reporter.reported == Some(old.3);
        // Keep the previous ring and slot alive until the mixer has swapped
        // its references. Decoder destruction remains on the worker/reaper.
        *retired = Some(RetiredPlayback {
            _active: old,
            _slot: old_slot,
            already_reported,
            transition: next.transition.clone(),
        });
    }
    let track = next.metadata.track_id;
    let duration = next.metadata.duration_ms;
    let playback_id = next.transition.playback_id;
    *active = Some((track, next.controller, duration, playback_id));
    *slot = Some(next.slot);
    if requires_native {
        let native = platform.as_mut().ok_or(PlaybackError::DeviceUnavailable)?;
        if !native.supports_gapless_handoff() {
            return Err(PlaybackError::DeviceUnavailable);
        }
        native.handoff_metadata(&next.metadata)?;
    } else {
        let _ = optional_native_call(platform, |native| native.prepare(&next.metadata));
    }
    Ok(true)
}

struct ListeningReporter {
    sender: Arc<std::sync::OnceLock<ListeningSender>>,
    reported: Option<Uuid>,
}

impl ListeningReporter {
    fn report(&mut self, track_id: Uuid, playback_id: Uuid, duration_ms: u64, listened_ms: u64) {
        // Three seconds exclude accidental launches even for short clips;
        // longer tracks qualify after half their duration or 30 seconds.
        let threshold = if duration_ms == 0 {
            30_000
        } else {
            (duration_ms / 2).clamp(3_000, 30_000)
        };
        if self.reported == Some(playback_id) || listened_ms < threshold {
            return;
        }
        if let Some(sender) = self.sender.get() {
            self.reported = Some(playback_id);
            let at_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis()
                .min(u64::MAX as u128) as u64;
            let _ = sender.send(QualifiedListening {
                track_id,
                playback_id,
                at_ms,
            });
        }
    }

    fn finish(&mut self, active: &mut Option<ActivePlayback>) {
        if let Some((track, controller, duration, playback_id)) = active.take() {
            controller.stop();
            self.report(track, playback_id, duration, controller.listened_ms());
        }
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod listening_tests {
    use super::*;

    #[test]
    fn history_reports_qualified_occurrences_once_even_with_repeated_track() {
        let (sender, mut receiver) = tokio::sync::mpsc::unbounded_channel();
        let mut reporter = ListeningReporter {
            sender: Arc::new(std::sync::OnceLock::from(sender)),
            reported: None,
        };
        let track = Uuid::new_v4();
        let first = Uuid::new_v4();
        reporter.report(track, first, 180_000, 29_999);
        assert!(receiver.try_recv().is_err());
        reporter.report(track, first, 180_000, 30_000);
        reporter.report(track, first, 180_000, 100_000);
        let occurrence = receiver.try_recv().unwrap();
        assert_eq!(occurrence.track_id, track);
        assert_eq!(occurrence.playback_id, first);
        assert!(receiver.try_recv().is_err());
        let second = Uuid::new_v4();
        reporter.report(track, second, 8_000, 3_999);
        assert!(receiver.try_recv().is_err());
        reporter.report(track, second, 8_000, 4_000);
        assert_eq!(receiver.try_recv().unwrap().playback_id, second);
        let accidental = Uuid::new_v4();
        reporter.report(track, accidental, 1_000, 1_000);
        reporter.report(track, accidental, 0, 29_999);
        assert!(receiver.try_recv().is_err());
    }
}

/// Only the control worker and command callers take this mutex. The mixer
/// sees exclusively the atomic gate owned by its current BoundarySlot.
struct TimerControl {
    timer: SleepTimer,
    current: Option<(Uuid, Arc<BoundarySlot>)>,
    updates: watch::Sender<SleepTimerState>,
}

impl TimerControl {
    fn new(updates: watch::Sender<SleepTimerState>) -> Self {
        Self {
            timer: SleepTimer::default(),
            current: None,
            updates,
        }
    }
    fn publish(&self, now: std::time::Instant) {
        let state = self.timer.state(now);
        self.updates.send_if_modified(|old| {
            if *old == state {
                false
            } else {
                *old = state;
                true
            }
        });
    }
    fn disarm(&self) {
        if let Some((_, slot)) = &self.current {
            slot.disarm_sleep();
        }
    }
    fn cancel_end(&mut self) {
        self.disarm();
        if self.timer.is_end() {
            self.timer.cancel();
            self.publish(std::time::Instant::now());
        }
    }
    fn replace_current(&mut self, next: Option<(Uuid, Arc<BoundarySlot>)>) {
        self.cancel_end();
        self.current = next;
    }
    fn set_end(&mut self, expected: Option<Uuid>) -> Result<(), PlaybackError> {
        let (id, slot) = self.current.as_ref().ok_or(PlaybackError::Closed)?;
        if expected.is_some_and(|expected| expected != *id) || !slot.arm_sleep() {
            return Err(PlaybackError::Closed);
        }
        self.timer.set_end();
        self.publish(std::time::Instant::now());
        Ok(())
    }
    fn set_timed(&mut self, duration: std::time::Duration) {
        self.disarm();
        let now = std::time::Instant::now();
        self.timer.set(now, duration);
        self.publish(now);
    }
    fn cancel(&mut self) {
        self.disarm();
        self.timer.cancel();
        self.publish(std::time::Instant::now());
    }
    fn release_hold(&mut self) {
        if let Some((_, slot)) = &self.current
            && slot.sleep_held()
        {
            slot.release_sleep();
            self.cancel_end();
        }
    }
    fn seek(&mut self, controller: &PcmController, position: u64) -> Result<(), PlaybackError> {
        if let Some((_, slot)) = &self.current {
            slot.begin_seek();
        }
        let result = controller.seek(position);
        if let Some((_, slot)) = &self.current {
            slot.finish_seek(
                result.is_ok()
                    && self.timer.is_end()
                    && self.timer.state(std::time::Instant::now()).active,
            );
        }
        result
    }
    fn tick(&mut self, now: std::time::Instant) -> bool {
        let end = self.timer.is_end()
            && self.timer.state(now).active
            && self
                .current
                .as_ref()
                .is_some_and(|(_, slot)| slot.acknowledge_sleep());
        if end {
            self.timer.expire_end();
        }
        let timed = self.timer.tick(now);
        self.publish(now);
        end || timed
    }
}

fn timer_lock(control: &Mutex<TimerControl>) -> std::sync::MutexGuard<'_, TimerControl> {
    control
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// Opens a real OS output device and keeps the cache lease while its decoder reads.
pub struct PlaybackEngine {
    navigation: Option<tokio::sync::mpsc::Receiver<PlaybackNavigation>>,
    commands: std::sync::mpsc::SyncSender<Command>,
    state: watch::Receiver<PlaybackState>,
    progress: watch::Receiver<Option<PlaybackProgressSample>>,
    listening: Arc<std::sync::OnceLock<ListeningSender>>,
    closing: Arc<AtomicBool>,
    gapless_supported: bool,
    equalizer: watch::Receiver<EqualizerConfig>,
    sleep_timer: watch::Receiver<SleepTimerState>,
    timer_control: Arc<Mutex<TimerControl>>,
    worker: Option<std::thread::JoinHandle<()>>,
}
enum Command {
    Play {
        playback_id: Uuid,
        request: Box<PlayRequest>,
    },
    Arm(Box<ArmRequest>),
    Pause,
    Resume,
    Stop,
    Seek(u64),
    Volume(f32),
    Equalizer(EqualizerConfig),
    TimerChanged,
    AudioEffects {
        crossfade_ms: u32,
        normalization: bool,
    },
    Artwork {
        track_id: Uuid,
        playback_id: Option<Uuid>,
        bytes: Vec<u8>,
    },
    Shutdown,
    #[cfg(test)]
    DeviceFailure,
}

enum PlayRequest {
    Input {
        metadata: PlaybackMetadata,
        input: PlaybackInput,
        position_ms: u64,
    },
    Prepared(PreparedPlayback),
}

fn open_output(failed: Arc<AtomicBool>) -> Result<rodio::OutputStream, rodio::StreamError> {
    use rodio::cpal::traits::HostTrait;
    let open = |builder: rodio::OutputStreamBuilder| {
        let failed = failed.clone();
        builder
            .with_error_callback(move |_| failed.store(true, Ordering::Release))
            .open_stream_or_fallback()
    };
    rodio::OutputStreamBuilder::from_default_device()
        .and_then(open)
        .or_else(|original| {
            rodio::cpal::default_host()
                .output_devices()
                .ok()
                .and_then(|mut devices| {
                    devices.find_map(|device| {
                        rodio::OutputStreamBuilder::from_device(device)
                            .and_then(open)
                            .ok()
                    })
                })
                .ok_or(original)
        })
}
impl PlaybackEngine {
    #[cfg(not(target_os = "android"))]
    pub fn open() -> Result<Self, PlaybackError> {
        Self::open_inner(None, false)
    }
    /// Android callers must supply the native platform bridge, which establishes
    /// its native service registration before AAudio touches the JNI context.
    pub fn open_with_platform(platform: Arc<dyn PlaybackPlatform>) -> Result<Self, PlaybackError> {
        Self::open_inner(Some(platform), false)
    }
    /// The backend owns queue resolution and must consume Stop from the same
    /// navigation receiver as Next/Previous even while resolution is pending.
    pub fn open_with_managed_platform(
        platform: Arc<dyn PlaybackPlatform>,
    ) -> Result<Self, PlaybackError> {
        Self::open_inner(Some(platform), true)
    }
    fn open_inner(
        platform: Option<Arc<dyn PlaybackPlatform>>,
        managed_stop: bool,
    ) -> Result<Self, PlaybackError> {
        let (tx, rx) = std::sync::mpsc::sync_channel(32);
        let (navigation_tx, navigation_rx) =
            tokio::sync::mpsc::channel(if managed_stop { 17 } else { 16 });
        let controls = PlaybackControls {
            navigation: Arc::new(Mutex::new(navigation_tx)),
            managed_stop,
            commands: tx.clone(),
        };
        let (state_tx, state) = watch::channel(PlaybackState::Idle);
        let (progress_tx, progress) = watch::channel(None);
        let (eq_tx, equalizer) = watch::channel(EqualizerConfig::default());
        let (timer_tx, sleep_timer) = watch::channel(SleepTimerState::default());
        let timer_control = Arc::new(Mutex::new(TimerControl::new(timer_tx)));
        let worker_timer = timer_control.clone();
        let listening = Arc::new(std::sync::OnceLock::new());
        let mut listening_reporter = ListeningReporter {
            sender: listening.clone(),
            reported: None,
        };
        let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
        let closing = Arc::new(AtomicBool::new(false));
        let closed = closing.clone();
        let worker = std::thread::Builder::new()
            .name("kiyora-audio".into())
            .spawn(move || {
                // A media session is optional. Its failure must never make
                // an otherwise usable local audio device unavailable.
                let mut platform = connect_optional_platform(platform, controls);
                let requires_native = cfg!(target_os = "android");
                if requires_native && platform.is_none() {
                    let _ = ready_tx.send(None);
                    state_tx.send_replace(PlaybackState::Failed {
                        track_id: None,
                        code: "AUDIO_FOCUS_UNAVAILABLE".into(),
                    });
                    return;
                }
                let device_failed = Arc::new(AtomicBool::new(false));
                let mut stream = match open_output(device_failed.clone()) {
                    Ok(stream) => Some(stream),
                    Err(_) => {
                        let _ = ready_tx.send(None);
                        state_tx.send_replace(PlaybackState::Failed {
                            track_id: None,
                            code: "AUDIO_DEVICE_UNAVAILABLE".into(),
                        });
                        return;
                    }
                };
                let gapless_supported = !requires_native || platform.as_ref().is_some_and(|native| native.supports_gapless_handoff());
                let _ = ready_tx.send(Some(gapless_supported));
                let mut sink: Option<rodio::Sink> = None;
                let mut active: Option<ActivePlayback> = None;
                let mut boundary_slot: Option<Arc<BoundarySlot>> = None;
                let mut armed: Option<ArmedPlayback> = None;
                let mut retired: Option<RetiredPlayback> = None;
                let mut paused = false;
                let mut volume = 1.0f32;
                let effects = Arc::new(AudioEffects::default());
                let mut reported_underruns = 0u64;
                let mut native_state: Option<PlaybackState> = None;
                let mut native_updated = std::time::Instant::now();
                let mut publish_adoption = false;
                macro_rules! reconcile {
                    () => {
                        match reconcile_boundary(&mut active, &mut boundary_slot, &mut armed, &mut retired, &mut listening_reporter, &mut platform, requires_native) {
                            Ok(true) => {
                                timer_lock(&worker_timer).replace_current(active.as_ref().zip(boundary_slot.as_ref()).map(|(active, slot)| (active.3, slot.clone())));
                                publish_adoption = true;
                                reported_underruns = 0;
                                native_state = None;
                            }
                            Ok(false) => {}
                            Err(_) => {
                                let track_id = active.as_ref().map(|(track, ..)| *track);
                                if let Some(current) = sink.take() { current.stop(); }
                                listening_reporter.finish(&mut active);
                                boundary_slot = None;
                                timer_lock(&worker_timer).replace_current(None);
                                progress_tx.send_replace(None);
                                if let Some(native) = &mut platform { native.stop(); }
                                paused = false;
                                publish_adoption = false;
                                native_state = None;
                                state_tx.send_replace(PlaybackState::Failed { track_id, code: "AUDIO_FOCUS_UNAVAILABLE".into() });
                            }
                        }
                    };
                }
                while !closed.load(Ordering::Acquire) {
                    let now = std::time::Instant::now();
                    let wait = {
                        let timer = timer_lock(&worker_timer);
                        if sink.is_some() && !paused {
                            // Active audio still needs bounded polling for
                            // track boundaries, buffering and device failure.
                            Some(timer.timer.wait(now, std::time::Duration::from_millis(100)))
                        } else {
                            // No audio is being consumed. Commands wake the
                            // worker, including TimerChanged when a deadline
                            // is added, replaced or cancelled.
                            timer.timer.deadline_wait(now)
                        }
                    };
                    let command = match wait {
                        Some(wait) => rx.recv_timeout(wait),
                        None => rx.recv().map_err(|_| std::sync::mpsc::RecvTimeoutError::Disconnected),
                    };
                    if matches!(&command, Ok(Command::Play { .. } | Command::Stop | Command::Seek(_) | Command::Shutdown))
                        || (requires_native && matches!(&command, Ok(Command::Pause)))
                        || device_failed.load(Ordering::Acquire)
                    {
                        cancel_armed(&armed);
                    }
                    reconcile!();
                    if matches!(&command, Ok(Command::Stop | Command::Seek(_) | Command::Shutdown))
                        && let Some(old) = &retired {
                        old._active.1.stop();
                    }
                    match command {
                        Ok(Command::Play { playback_id, request }) => {
                            let prepared = match *request {
                                PlayRequest::Prepared(prepared) => prepared,
                                PlayRequest::Input { metadata, input, position_ms } => {
                                    let track = metadata.track_id;
                                    match PreparedPlayback::start(metadata, input, position_ms) {
                                        Ok(prepared) => prepared,
                                        Err(_) => {
                                            tracing::warn!(track_id = %track, "replacement decoder could not be created");
                                            if active.is_none() {
                                                state_tx.send_replace(PlaybackState::Failed { track_id: Some(track), code: "DECODER_ERROR".into() });
                                            }
                                            continue;
                                        }
                                    }
                                }
                            };
                            let PreparedPlayback { metadata, controller, source } = prepared;
                            controller.set_fade_reserve(effects.get().0);
                            controller.set_normalization_analysis(effects.get().1);
                            let track = metadata.track_id;
                            let duration_ms = metadata.duration_ms;
                            if controller.failure().is_some() {
                                tracing::warn!(track_id = %track, "prepared replacement decoder has already failed");
                                if active.is_none() {
                                    state_tx.send_replace(PlaybackState::Failed { track_id: Some(track), code: "DECODER_ERROR".into() });
                                }
                                continue;
                            }
                            if device_failed.swap(false, Ordering::AcqRel) {
                                stream = None;
                            }
                            if stream.is_none() {
                                stream = open_output(device_failed.clone()).ok();
                            }
                            let Some(output) = &stream else {
                                if active.is_none() {
                                    state_tx.send_replace(PlaybackState::Failed {
                                        track_id: Some(track),
                                        code: "AUDIO_DEVICE_UNAVAILABLE".into(),
                                    });
                                }
                                continue;
                            };
                            if !transport_authorized(&mut platform, requires_native, |native| native.prepare(&metadata)) {
                                tracing::warn!(track_id = %track, "native media session preparation failed");
                                if requires_native {
                                    if active.is_none() {
                                        state_tx.send_replace(PlaybackState::Failed {
                                            track_id: Some(track),
                                            code: "AUDIO_FOCUS_UNAVAILABLE".into(),
                                        });
                                    }
                                    continue;
                                }
                            }
                            if closed.load(Ordering::Acquire) {
                                break;
                            }
                            let next = rodio::Sink::connect_new(output.mixer());
                            next.pause();
                            next.set_volume(volume);
                            let slot = Arc::new(BoundarySlot::default());
                            next.append(PcmSequence::with_effects(source, slot.clone(), effects.clone()));
                            // Keep the current decoder audible until the new
                            // decoder, output and native transport all succeed.
                            // Rejecting a replacement must not consume its
                            // predecessor or lose the active cache lease.
                            if let Some(old) = sink.take() {
                                old.stop();
                            }
                            if let Some(old) = &retired { old._active.1.stop(); }
                            listening_reporter.finish(&mut active);
                            progress_tx.send_replace(None);
                            native_state = None;
                            timer_lock(&worker_timer).replace_current(Some((playback_id, slot.clone())));
                            next.play();
                            sink = Some(next);
                            active = Some((track, controller, duration_ms, playback_id));
                            boundary_slot = Some(slot);
                            reported_underruns = 0;
                            paused = false;
                        }
                        Ok(Command::Arm(mut request)) => {
                            if retired.as_ref().is_some_and(|old| old.transition.token.switched.load(Ordering::Acquire)) { finish_retired(&mut retired, &mut listening_reporter); }
                            if !gapless_supported || armed.is_some()
                                || retired.as_ref().is_some_and(|old| old.transition.playback_id != request.predecessor)
                                || sink.as_ref().is_none_or(|sink| sink.empty())
                                || request.transition.is_cancelled()
                            {
                                continue;
                            }
                            let (Some((_, predecessor, _, playback_id)), Some(slot)) = (&active, &boundary_slot) else { continue; };
                            if *playback_id != request.predecessor || predecessor.seek_revision() != request.seek_revision {
                                continue;
                            }
                            let Some(prepared) = request.prepared.take() else { continue; };
                            let PreparedPlayback { metadata, controller, source } = prepared;
                            if !controller.ready() || controller.position_ms() != 0 {
                                request.transition.cancel();
                                continue;
                            }
                            controller.set_fade_reserve(effects.get().0);
                            controller.set_normalization_analysis(effects.get().1);
                            controller.set_paused(paused);
                            let next_slot = Arc::new(BoundarySlot::default());
                            if slot.attach(source, request.seek_revision, request.transition.token.clone(), next_slot.clone()) {
                                armed = Some(ArmedPlayback { transition: request.transition.clone(), metadata, controller, slot: next_slot });
                            }
                        }
                        Ok(Command::Pause) => {
                            if let Some(current) = &sink {
                                current.pause();
                                paused = true;
                                if let Some((_, controller, ..)) = &active { controller.set_paused(true); }
                                if let Some(next) = &armed { next.controller.set_paused(true); }
                                if !transport_authorized(&mut platform, requires_native, |native| native.pause()) {
                                    tracing::warn!("native media session pause failed");
                                }
                            }
                        }
                        Ok(Command::Resume) => {
                            if let Some(current) = &sink {
                                if !transport_authorized(&mut platform, requires_native, |native| native.resume()) {
                                    tracing::warn!("native media session resume failed");
                                    if requires_native {
                                        continue;
                                    }
                                }
                                timer_lock(&worker_timer).release_hold();
                                if let Some((_, controller, ..)) = &active { controller.set_paused(false); }
                                if let Some(next) = &armed { next.controller.set_paused(false); }
                                current.play();
                                paused = false;
                            }
                        }
                        Ok(Command::Stop) => {
                            {
                                let mut timer = timer_lock(&worker_timer);
                                timer.cancel();
                                timer.replace_current(None);
                            }
                            if let Some(current) = sink.take() {
                                current.stop();
                            }
                            listening_reporter.finish(&mut active);
                            boundary_slot = None;
                            progress_tx.send_replace(None);
                            paused = false;
                            if let Some(native) = &mut platform {
                                native.stop();
                            }
                            state_tx.send_replace(PlaybackState::Idle);
                        }
                        Ok(Command::Seek(position)) => {
                            if let Some((track, controller, _, _)) = &active
                                && timer_lock(&worker_timer).seek(controller, position).is_err()
                            {
                                if let Some(current) = sink.take() {
                                    current.stop();
                                }
                                state_tx.send_replace(PlaybackState::Failed {
                                    track_id: Some(*track),
                                    code: "SEEK_ERROR".into(),
                                });
                                listening_reporter.finish(&mut active);
                                boundary_slot = None;
                                timer_lock(&worker_timer).replace_current(None);
                                if let Some(native) = &mut platform {
                                    native.stop();
                                }
                            }
                        }
                        Ok(Command::Artwork { track_id, playback_id, bytes }) => {
                            if active.as_ref().is_some_and(|(id, _, _, occurrence)| *id == track_id && playback_id.is_none_or(|expected| expected == *occurrence))
                                && let Some(native) = &mut platform
                            {
                                // Artwork failure never interrupts audio.
                                let _ = native.artwork(track_id, &bytes);
                            }
                        }
                        Ok(Command::AudioEffects { crossfade_ms, normalization }) => {
                            effects.set(crossfade_ms, normalization);
                            let frames = effects.get().0;
                            if let Some((_, controller, ..)) = &active { controller.set_fade_reserve(frames); controller.set_normalization_analysis(normalization); }
                            if let Some(next) = &armed { next.controller.set_fade_reserve(frames); next.controller.set_normalization_analysis(normalization); }
                        }
                        Ok(Command::Equalizer(config)) => {
                            effects.1.set(config);
                            eq_tx.send_replace(config);
                        }
                        Ok(Command::TimerChanged) => {}
                        Ok(Command::Volume(value)) => {
                            volume = value;
                            if let Some(current) = &sink {
                                current.set_volume(volume);
                            }
                        }
                        Ok(Command::Shutdown)
                        | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                        #[cfg(test)]
                        Ok(Command::DeviceFailure) => device_failed.store(true, Ordering::Release),
                        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
                    }
                    let now = std::time::Instant::now();
                    let pause_for_timer = {
                        let mut timer = timer_lock(&worker_timer);
                        if timer.tick(now) && let Some(current) = &sink {
                            current.pause();
                            paused = true;
                            if let Some((_, controller, ..)) = &active { controller.set_paused(true); }
                            if let Some(next) = &armed { next.controller.set_paused(true); }
                            true
                        } else {
                            false
                        }
                    };
                    if pause_for_timer && !transport_authorized(&mut platform, requires_native, |native| native.pause()) {
                        tracing::warn!("native media session sleep pause failed");
                    }
                    if device_failed.swap(false, Ordering::AcqRel) {
                        cancel_armed(&armed);
                        let _ = reconcile_boundary(&mut active, &mut boundary_slot, &mut armed, &mut retired, &mut listening_reporter, &mut platform, requires_native);
                        let track_id = active.as_ref().map(|(track, ..)| *track);
                        if let Some(current) = sink.take() {
                            current.stop();
                        }
                        listening_reporter.finish(&mut active);
                        boundary_slot = None;
                        timer_lock(&worker_timer).replace_current(None);
                        stream = None;
                        if let Some(native) = &mut platform {
                            native.stop();
                        }
                        state_tx.send_replace(PlaybackState::Failed {
                            track_id,
                            code: "AUDIO_DEVICE_UNAVAILABLE".into(),
                        });
                        continue;
                    }
                    // Sink exhaustion is observed only after the mixer has
                    // completed its final boundary decision. Reconcile again
                    // before publishing Ended, including very short successors.
                    let ended = sink.as_ref().is_some_and(|current| current.empty());
                    reconcile!();
                    if let Some(next) = &armed { next.controller.ensure_normalization_analysis(); }
                    if let (Some(current), Some((track, controller, duration_ms, playback_id))) =
                        (&sink, &active)
                    {
                        controller.ensure_normalization_analysis();
                        let starvation = controller.underruns();
                        if starvation > reported_underruns {
                            // Only the independent audio-control worker logs.
                            // The device callback merely increments a counter.
                            tracing::warn!(
                                track_id = %track,
                                underruns = starvation,
                                "PCM playback starved"
                            );
                            reported_underruns = starvation;
                        }
                        let position_ms = controller.position_ms();
                        let listened_ms = controller.listened_ms();
                        listening_reporter.report(*track, *playback_id, *duration_ms, listened_ms);
                        let progress = Some(PlaybackProgressSample {
                            playback_id: *playback_id,
                            track_id: *track,
                            position_ms,
                            duration_ms: *duration_ms,
                            listened_ms,
                            paused,
                            seek_revision: controller.seek_revision(),
                        });
                        progress_tx.send_if_modified(|previous| {
                            if *previous == progress { false } else {
                                *previous = progress;
                                true
                            }
                        });
                        if let Some(code) = controller.failure() {
                            let track_id = *track;
                            cancel_armed(&armed);
                            armed = None;
                            current.stop();
                            sink = None;
                            listening_reporter.finish(&mut active);
                            boundary_slot = None;
                            timer_lock(&worker_timer).replace_current(None);
                            if let Some(native) = &mut platform {
                                native.stop();
                            }
                            state_tx.send_replace(PlaybackState::Failed {
                                track_id: Some(track_id),
                                code: code.into(),
                            });
                            continue;
                        }
                        let value = if ended {
                            PlaybackState::Ended {
                                track_id: *track,
                                playback_id: *playback_id,
                            }
                        } else if paused {
                            PlaybackState::Paused {
                                track_id: *track,
                                position_ms,
                                duration_ms: *duration_ms,
                            }
                        } else if controller.buffering() {
                            PlaybackState::Buffering {
                                track_id: *track,
                                position_ms,
                                duration_ms: *duration_ms,
                            }
                        } else {
                            PlaybackState::Playing {
                                track_id: *track,
                                position_ms,
                                duration_ms: *duration_ms,
                            }
                        };
                        let must_publish_native = native_state.as_ref().is_none_or(|previous| {
                            std::mem::discriminant(previous) != std::mem::discriminant(&value)
                                || state_track_id(previous) != state_track_id(&value)
                        }) || native_updated.elapsed() >= std::time::Duration::from_secs(1);
                        if must_publish_native {
                            if !transport_authorized(&mut platform, requires_native, |native| native.update(&value)) {
                                tracing::warn!(track_id = %track, "native media session update failed");
                            }
                            native_state = Some(value.clone());
                            native_updated = std::time::Instant::now();
                        }
                        if publish_adoption || *state_tx.borrow() != value {
                            state_tx.send_replace(value);
                            publish_adoption = false;
                        }
                        if ended {
                            cancel_armed(&armed);
                            armed = None;
                            sink = None;
                            listening_reporter.finish(&mut active);
                            boundary_slot = None;
                            timer_lock(&worker_timer).replace_current(None);
                            paused = false;
                            if let Some(native) = &mut platform {
                                native.stop();
                            }
                        }
                    }
                }
                cancel_armed(&armed);
                let _ = reconcile_boundary(&mut active, &mut boundary_slot, &mut armed, &mut retired, &mut listening_reporter, &mut platform, requires_native);
                if let Some(sink) = sink {
                    sink.stop();
                }
                listening_reporter.finish(&mut active);
                finish_retired(&mut retired, &mut listening_reporter);
                if let Some(native) = &mut platform {
                    native.stop();
                }
                state_tx.send_replace(PlaybackState::Idle);
                {
                    let mut timer = timer_lock(&worker_timer);
                    timer.cancel();
                    timer.replace_current(None);
                }
            })
            .map_err(|_| PlaybackError::DeviceUnavailable)?;
        let Some(gapless_supported) = ready_rx
            .recv()
            .map_err(|_| PlaybackError::DeviceUnavailable)?
        else {
            let _ = worker.join();
            return Err(PlaybackError::DeviceUnavailable);
        };
        Ok(Self {
            navigation: Some(navigation_rx),
            commands: tx,
            state,
            progress,
            listening,
            closing,
            gapless_supported,
            equalizer,
            sleep_timer,
            timer_control,
            worker: Some(worker),
        })
    }
    #[cfg(target_os = "android")]
    pub fn open() -> Result<Self, PlaybackError> {
        Err(PlaybackError::DeviceUnavailable)
    }
    pub fn state(&self) -> PlaybackState {
        self.state.borrow().clone()
    }
    /// Identity and consumed PCM position from the same audio worker sample.
    pub fn progress(&self) -> Option<PlaybackProgressSample> {
        *self.progress.borrow()
    }
    pub fn progress_changes(&self) -> watch::Receiver<Option<PlaybackProgressSample>> {
        self.progress.clone()
    }
    /// Opt in before issuing play commands. Only qualified occurrences enter
    /// this queue (at most one every three seconds); unlike watch, it cannot
    /// coalesce a track switch while the history writer is busy.
    pub fn take_listening(
        &mut self,
    ) -> Option<tokio::sync::mpsc::UnboundedReceiver<QualifiedListening>> {
        let (sender, receiver) = tokio::sync::mpsc::unbounded_channel();
        self.listening.set(sender).ok()?;
        Some(receiver)
    }
    pub fn take_navigation(&mut self) -> Option<tokio::sync::mpsc::Receiver<PlaybackNavigation>> {
        self.navigation.take()
    }
    pub fn set_artwork(&self, track_id: Uuid, bytes: Vec<u8>) -> Result<(), PlaybackError> {
        self.set_artwork_for_occurrence(track_id, None, bytes)
    }
    pub fn set_artwork_for_occurrence(
        &self,
        track_id: Uuid,
        playback_id: Option<Uuid>,
        bytes: Vec<u8>,
    ) -> Result<(), PlaybackError> {
        if bytes.len() > 256 * 1024 {
            return Err(PlaybackError::Media(MediaError::Artwork));
        }
        self.send(Command::Artwork {
            track_id,
            playback_id,
            bytes,
        })
    }
    pub fn state_changes(&self) -> watch::Receiver<PlaybackState> {
        self.state.clone()
    }
    pub fn play(
        &self,
        track: Uuid,
        lease: CacheLease,
        duration_ms: u64,
    ) -> Result<(), PlaybackError> {
        self.play_input(track, PlaybackInput::Cached(lease), duration_ms)
    }
    pub fn play_input(
        &self,
        track: Uuid,
        input: PlaybackInput,
        duration_ms: u64,
    ) -> Result<(), PlaybackError> {
        self.play_input_with_metadata(
            PlaybackMetadata {
                track_id: track,
                title: String::new(),
                performer: String::new(),
                duration_ms,
            },
            input,
        )
    }
    pub fn play_input_with_metadata(
        &self,
        metadata: PlaybackMetadata,
        input: PlaybackInput,
    ) -> Result<(), PlaybackError> {
        self.play_input_identified(metadata, input).map(|_| ())
    }
    pub fn play_input_identified(
        &self,
        metadata: PlaybackMetadata,
        input: PlaybackInput,
    ) -> Result<Uuid, PlaybackError> {
        self.play_input_identified_at(metadata, input, 0)
    }
    pub fn play_input_identified_at(
        &self,
        metadata: PlaybackMetadata,
        input: PlaybackInput,
        position_ms: u64,
    ) -> Result<Uuid, PlaybackError> {
        // Validate before enqueueing the replacement. A corrupt resume offset
        // must not stop the still-playing track on the audio worker.
        if (metadata.duration_ms != 0 && position_ms > metadata.duration_ms)
            || position_ms.checked_mul(96_000).is_none()
        {
            return Err(PlaybackError::Seek);
        }
        let playback_id = Uuid::new_v4();
        self.send(Command::Play {
            playback_id,
            request: Box::new(PlayRequest::Input {
                metadata,
                input,
                position_ms,
            }),
        })?;
        Ok(playback_id)
    }
    /// Adopt a previously prepared decoder. The queue owner must fence the
    /// candidate against its current navigation ticket before calling this.
    pub fn play_prepared(&self, prepared: PreparedPlayback) -> Result<Uuid, PlaybackError> {
        if prepared.failure().is_some() {
            return Err(PlaybackError::Decode);
        }
        let playback_id = Uuid::new_v4();
        self.send(Command::Play {
            playback_id,
            request: Box::new(PlayRequest::Prepared(prepared)),
        })?;
        Ok(playback_id)
    }
    /// Transfer a ready cached successor to the current sink without replacing
    /// its device. A rejected submission returns the decoder for Ended fallback.
    #[expect(
        clippy::result_large_err,
        reason = "return the existing decoder without allocating on rejection"
    )]
    pub fn arm_successor(
        &self,
        predecessor: Uuid,
        seek_revision: u64,
        prepared: PreparedPlayback,
    ) -> Result<GaplessTransition, PreparedPlayback> {
        if !self.gapless_supported || !prepared.is_ready() || prepared.controller.position_ms() != 0
        {
            return Err(prepared);
        }
        let transition = GaplessTransition {
            playback_id: Uuid::new_v4(),
            token: BoundaryToken::new(),
        };
        let request = ArmRequest {
            predecessor,
            seek_revision,
            transition: transition.clone(),
            prepared: Some(prepared),
        };
        match self.commands.try_send(Command::Arm(Box::new(request))) {
            Ok(()) => Ok(transition),
            Err(
                std::sync::mpsc::TrySendError::Full(Command::Arm(mut request))
                | std::sync::mpsc::TrySendError::Disconnected(Command::Arm(mut request)),
            ) => {
                transition.cancel();
                match request.prepared.take() {
                    Some(prepared) => Err(prepared),
                    None => unreachable!("unprocessed arm request owns decoder"),
                }
            }
            Err(_) => unreachable!("only an Arm command was submitted"),
        }
    }
    pub fn pause(&self) -> Result<(), PlaybackError> {
        self.send(Command::Pause)
    }
    pub fn resume(&self) -> Result<(), PlaybackError> {
        self.send(Command::Resume)
    }
    pub fn stop(&self) -> Result<(), PlaybackError> {
        self.send(Command::Stop)
    }
    pub fn seek(&self, position_ms: u64) -> Result<(), PlaybackError> {
        self.send(Command::Seek(position_ms))
    }
    pub fn set_volume(&self, volume: f32) -> Result<(), PlaybackError> {
        if !volume.is_finite() {
            return Err(PlaybackError::Seek);
        }
        self.send(Command::Volume(volume.clamp(0.0, 1.0)))
    }
    /// Runtime controls. Zero/false preserves the unprocessed gapless path.
    /// Up to five seconds of overlap when both PCM reserves are ready.
    /// Late staging, short tracks or slow decoding may shorten/skip the fade.
    /// The default logical producer reserve remains eight blocks.
    pub fn set_audio_effects(
        &self,
        crossfade_ms: u32,
        normalization: bool,
    ) -> Result<(), PlaybackError> {
        if crossfade_ms > MAX_CROSSFADE_MS {
            return Err(PlaybackError::Seek);
        }
        self.send(Command::AudioEffects {
            crossfade_ms,
            normalization,
        })
    }
    pub fn set_equalizer(&self, config: EqualizerConfig) -> Result<(), PlaybackError> {
        if !config.validate() {
            return Err(PlaybackError::Seek);
        }
        self.send(Command::Equalizer(config))
    }
    pub fn equalizer(&self) -> EqualizerConfig {
        *self.equalizer.borrow()
    }
    pub fn set_sleep_timer(&self, duration: std::time::Duration) -> Result<(), PlaybackError> {
        if duration.is_zero() || duration > MAX_SLEEP_TIMER {
            return Err(PlaybackError::Seek);
        }
        if self.closing.load(Ordering::Acquire) {
            return Err(PlaybackError::Closed);
        }
        let mut timer = timer_lock(&self.timer_control);
        self.send(Command::TimerChanged)?;
        timer.set_timed(duration);
        Ok(())
    }
    pub fn set_sleep_timer_end_of_track(&self) -> Result<(), PlaybackError> {
        self.set_sleep_timer_end_for_occurrence(None)
    }
    pub fn set_sleep_timer_end_for_occurrence(
        &self,
        expected: Option<Uuid>,
    ) -> Result<(), PlaybackError> {
        if self.closing.load(Ordering::Acquire) {
            return Err(PlaybackError::Closed);
        }
        timer_lock(&self.timer_control).set_end(expected)
    }
    /// Called when the queue invalidates an occurrence, before resolving its
    /// replacement. A timed countdown is deliberately not affected.
    pub fn cancel_end_of_track_timer(&self) {
        timer_lock(&self.timer_control).cancel_end();
    }
    pub fn cancel_sleep_timer(&self) -> Result<(), PlaybackError> {
        let mut timer = timer_lock(&self.timer_control);
        self.send(Command::TimerChanged)?;
        timer.cancel();
        Ok(())
    }
    pub fn sleep_timer(&self) -> SleepTimerState {
        *self.sleep_timer.borrow()
    }
    pub fn sleep_timer_changes(&self) -> watch::Receiver<SleepTimerState> {
        self.sleep_timer.clone()
    }
    pub fn shutdown(&self) {
        self.closing.store(true, Ordering::Release);
        let _ = self.commands.try_send(Command::Shutdown);
    }
    fn send(&self, command: Command) -> Result<(), PlaybackError> {
        self.commands
            .try_send(command)
            .map_err(|_| PlaybackError::Closed)
    }
}
impl Drop for PlaybackEngine {
    fn drop(&mut self) {
        self.shutdown();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

#[cfg(all(test, not(target_os = "android")))]
#[allow(clippy::unwrap_used)]
mod output_tests {
    use super::*;
    use sha2::{Digest, Sha256};

    #[test]
    #[ignore = "requires an explicitly configured audio output; use an isolated ALSA null device in CI"]
    fn output_device_failure_releases_media_and_next_play_reopens() {
        let dir = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(dir.path(), 1024 * 1024).unwrap();
        let path =
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../../spec/test-vectors/audio/tone.flac");
        let hash = hex::encode(Sha256::digest(std::fs::read(&path).unwrap()));
        let lease = cache.insert("tone".into(), &path, &hash, false).unwrap();
        let player = PlaybackEngine::open().unwrap();
        let track = Uuid::new_v4();
        let wait = |predicate: fn(&PlaybackState) -> bool| {
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
            while !predicate(&player.state()) {
                assert!(std::time::Instant::now() < deadline, "{:?}", player.state());
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
        };
        player.play(track, lease, 300).unwrap();
        player.pause().unwrap();
        wait(|state| matches!(state, PlaybackState::Paused { .. }));
        assert_eq!(cache.clear_unpinned().unwrap(), 0);
        // Emulate the CPAL callback signal, while using a real output/mixer/decoder.
        player.send(Command::DeviceFailure).unwrap();
        wait(
            |state| matches!(state, PlaybackState::Failed { code, .. } if code == "AUDIO_DEVICE_UNAVAILABLE"),
        );
        assert!(cache.clear_unpinned().unwrap() > 0);
        let lease = cache.insert("tone".into(), &path, &hash, false).unwrap();
        player.play(track, lease, 300).unwrap();
        player.pause().unwrap();
        wait(|state| matches!(state, PlaybackState::Paused { .. }));
        assert_eq!(cache.clear_unpinned().unwrap(), 0);
        drop(player);
        assert!(cache.clear_unpinned().unwrap() > 0);
    }
}

/// Decodes a selected local file through the configured format decoders without
/// opening an audio device, used for diagnostics and format validation.
pub fn decode_all(path: &Path) -> Result<(u64, u64), PlaybackError> {
    let decoder = rodio::Decoder::try_from(BufReader::new(
        File::open(path).map_err(|_| PlaybackError::Decode)?,
    ))
    .map_err(|_| PlaybackError::Decode)?;
    let duration = rodio::Source::total_duration(&decoder).ok_or(PlaybackError::Decode)?;
    let duration_ms = u64::try_from(duration.as_millis()).unwrap_or(u64::MAX);
    let count = decoder.count();
    if count == 0 {
        return Err(PlaybackError::Decode);
    }
    Ok((duration_ms, u64::try_from(count).unwrap_or(u64::MAX)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    #[allow(clippy::unwrap_used)]
    fn invalid_resume_position_is_rejected_before_replacing_audio() {
        use sha2::Digest;
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let path = root.path().join("track.bin");
        let bytes = b"audio is validated later by the decoder";
        std::fs::write(&path, bytes).unwrap();
        let hash = hex::encode(sha2::Sha256::digest(bytes));
        let (tx, rx) = std::sync::mpsc::sync_channel(2);
        let (_state_tx, state) = watch::channel(PlaybackState::Idle);
        let (_progress_tx, progress) = watch::channel(None);
        let player = PlaybackEngine {
            navigation: None,
            commands: tx,
            state,
            progress,
            listening: Arc::new(std::sync::OnceLock::new()),
            closing: Arc::new(AtomicBool::new(false)),
            gapless_supported: true,
            equalizer: watch::channel(EqualizerConfig::default()).1,
            sleep_timer: watch::channel(SleepTimerState::default()).1,
            timer_control: Arc::new(Mutex::new(TimerControl::new(
                watch::channel(SleepTimerState::default()).0,
            ))),
            worker: None,
        };
        let track_id = Uuid::new_v4();
        for (duration_ms, position_ms) in [(100, 101), (0, u64::MAX)] {
            let lease = cache
                .insert(format!("{position_ms}"), &path, &hash, false)
                .unwrap();
            let outcome = player.play_input_identified_at(
                PlaybackMetadata {
                    track_id,
                    title: String::new(),
                    performer: String::new(),
                    duration_ms,
                },
                PlaybackInput::Cached(lease),
                position_ms,
            );
            assert!(matches!(outcome, Err(PlaybackError::Seek)));
            assert!(
                rx.try_recv().is_err(),
                "invalid resume must not enqueue Play"
            );
        }
        assert_eq!(player.state(), PlaybackState::Idle);
    }

    #[test]
    #[allow(clippy::unwrap_used)]
    fn failed_prepared_decoder_is_rejected_before_replacing_audio() {
        use sha2::Digest;
        let root = tempfile::tempdir().unwrap();
        let cache = crate::CacheManager::open(root.path().join("cache"), 1_000_000).unwrap();
        let path = root.path().join("corrupt.bin");
        let bytes = b"definitely not a supported audio format";
        std::fs::write(&path, bytes).unwrap();
        let lease = cache
            .insert(
                "bad".into(),
                &path,
                &hex::encode(sha2::Sha256::digest(bytes)),
                false,
            )
            .unwrap();
        let prepared = PreparedPlayback::start(
            PlaybackMetadata {
                track_id: Uuid::new_v4(),
                title: String::new(),
                performer: String::new(),
                duration_ms: 1_000,
            },
            PlaybackInput::Cached(lease),
            0,
        )
        .unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        while prepared.failure().is_none() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        let (tx, rx) = std::sync::mpsc::sync_channel(2);
        let (_state_tx, state) = watch::channel(PlaybackState::Idle);
        let (_progress_tx, progress) = watch::channel(None);
        let player = PlaybackEngine {
            navigation: None,
            commands: tx,
            state,
            progress,
            listening: Arc::new(std::sync::OnceLock::new()),
            closing: Arc::new(AtomicBool::new(false)),
            gapless_supported: true,
            equalizer: watch::channel(EqualizerConfig::default()).1,
            sleep_timer: watch::channel(SleepTimerState::default()).1,
            timer_control: Arc::new(Mutex::new(TimerControl::new(
                watch::channel(SleepTimerState::default()).0,
            ))),
            worker: None,
        };
        assert!(matches!(
            player.play_prepared(prepared),
            Err(PlaybackError::Decode)
        ));
        assert!(
            rx.try_recv().is_err(),
            "failed successor must not be queued"
        );
    }

    #[test]
    fn android_transport_refuses_denied_focus_and_can_retry_the_same_session() {
        struct FocusNative {
            attempts: Arc<AtomicUsize>,
            stops: Arc<AtomicUsize>,
        }
        impl PlatformPlaybackSession for FocusNative {
            fn prepare(&mut self, _: &PlaybackMetadata) -> Result<(), PlaybackError> {
                if self.attempts.fetch_add(1, Ordering::SeqCst) == 0 {
                    Err(PlaybackError::DeviceUnavailable)
                } else {
                    Ok(())
                }
            }
            fn pause(&mut self) -> Result<(), PlaybackError> {
                Ok(())
            }
            fn resume(&mut self) -> Result<(), PlaybackError> {
                if self.attempts.fetch_add(1, Ordering::SeqCst) == 2 {
                    Err(PlaybackError::DeviceUnavailable)
                } else {
                    Ok(())
                }
            }
            fn update(&mut self, _: &PlaybackState) -> Result<(), PlaybackError> {
                Ok(())
            }
            fn stop(&mut self) {
                self.stops.fetch_add(1, Ordering::SeqCst);
            }
        }
        let attempts = Arc::new(AtomicUsize::new(0));
        let stops = Arc::new(AtomicUsize::new(0));
        let mut session: Option<Box<dyn PlatformPlaybackSession>> = Some(Box::new(FocusNative {
            attempts: attempts.clone(),
            stops: stops.clone(),
        }));
        let metadata = PlaybackMetadata {
            track_id: Uuid::new_v4(),
            title: "Focus".into(),
            performer: String::new(),
            duration_ms: 1000,
        };
        assert!(!transport_authorized(&mut session, true, |p| p.prepare(&metadata)));
        assert!(session.is_some(), "focus denial must permit later retry");
        assert!(transport_authorized(&mut session, true, |p| p.prepare(&metadata)));
        assert!(!transport_authorized(&mut session, true, |p| p.resume()));
        assert!(transport_authorized(&mut session, true, |p| p.resume()));
        assert_eq!(stops.load(Ordering::SeqCst), 0);
        assert_eq!(attempts.load(Ordering::SeqCst), 4);
        assert!(!transport_authorized(&mut None, true, |p| p.resume()));
        assert!(transport_authorized(&mut None, false, |p| p.resume()));
    }

    #[test]
    fn optional_native_failures_disable_only_system_integration() {
        struct FailedConnect(Arc<AtomicUsize>);
        impl PlaybackPlatform for FailedConnect {
            fn connect(
                &self,
                _: PlaybackControls,
            ) -> Result<Box<dyn PlatformPlaybackSession>, PlaybackError> {
                self.0.fetch_add(1, Ordering::SeqCst);
                Err(PlaybackError::DeviceUnavailable)
            }
        }
        struct FailedNative(Arc<AtomicUsize>);
        impl PlatformPlaybackSession for FailedNative {
            fn prepare(&mut self, _: &PlaybackMetadata) -> Result<(), PlaybackError> {
                Err(PlaybackError::DeviceUnavailable)
            }
            fn pause(&mut self) -> Result<(), PlaybackError> {
                Err(PlaybackError::DeviceUnavailable)
            }
            fn resume(&mut self) -> Result<(), PlaybackError> {
                Err(PlaybackError::DeviceUnavailable)
            }
            fn update(&mut self, _: &PlaybackState) -> Result<(), PlaybackError> {
                Err(PlaybackError::DeviceUnavailable)
            }
            fn stop(&mut self) {
                self.0.fetch_add(1, Ordering::SeqCst);
            }
        }

        let called = Arc::new(AtomicUsize::new(0));
        let (commands, _) = std::sync::mpsc::sync_channel(1);
        let (navigation, _) = tokio::sync::mpsc::channel(1);
        let controls = PlaybackControls {
            navigation: Arc::new(Mutex::new(navigation)),
            commands,
            managed_stop: false,
        };
        assert!(
            connect_optional_platform(Some(Arc::new(FailedConnect(called.clone()))), controls,)
                .is_none()
        );
        assert_eq!(called.load(Ordering::SeqCst), 1);

        let metadata = PlaybackMetadata {
            track_id: Uuid::nil(),
            title: String::new(),
            performer: String::new(),
            duration_ms: 1,
        };
        for operation in 0..4 {
            let mut native: Option<Box<dyn PlatformPlaybackSession>> =
                Some(Box::new(FailedNative(called.clone())));
            let succeeded = match operation {
                0 => optional_native_call(&mut native, |p| p.prepare(&metadata)),
                1 => optional_native_call(&mut native, |p| p.pause()),
                2 => optional_native_call(&mut native, |p| p.resume()),
                _ => optional_native_call(&mut native, |p| p.update(&PlaybackState::Idle)),
            };
            assert!(!succeeded);
            assert!(native.is_none());
            // A missing registration is harmless for future native updates.
            assert!(optional_native_call(&mut native, |p| p.pause()));
        }
        assert_eq!(called.load(Ordering::SeqCst), 5);
    }

    #[test]
    #[allow(clippy::unwrap_used)]
    fn managed_stop_keeps_order_and_has_capacity_when_navigation_is_full() {
        let (commands, decoder) = std::sync::mpsc::sync_channel(1);
        let (navigation, mut receiver) = tokio::sync::mpsc::channel(3);
        let controls = PlaybackControls {
            navigation: Arc::new(Mutex::new(navigation)),
            commands,
            managed_stop: true,
        };
        controls.next().unwrap();
        controls.previous().unwrap();
        assert!(controls.next().is_err());
        controls.stop().unwrap();
        controls.stop().unwrap(); // Full mailbox already ends in Stop.
        assert_eq!(receiver.try_recv().unwrap(), PlaybackNavigation::Next);
        assert_eq!(receiver.try_recv().unwrap(), PlaybackNavigation::Previous);
        assert_eq!(receiver.try_recv().unwrap(), PlaybackNavigation::Stop);
        assert!(receiver.try_recv().is_err());
        assert!(decoder.try_recv().is_err()); // The backend owns the stop.
        let standalone = PlaybackControls {
            managed_stop: false,
            ..controls
        };
        standalone.stop().unwrap();
        assert!(matches!(decoder.try_recv().unwrap(), Command::Stop));
    }

    #[test]
    #[allow(clippy::expect_used)]
    fn decodes_pcm_wav_without_audio_hardware() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("tone.wav");
        let samples = [0i16; 4_800];
        let data_len = (samples.len() * 2) as u32;
        let mut wav = Vec::new();
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(36 + data_len).to_le_bytes());
        wav.extend_from_slice(b"WAVEfmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&48_000u32.to_le_bytes());
        wav.extend_from_slice(&96_000u32.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&data_len.to_le_bytes());
        for sample in samples {
            wav.extend_from_slice(&sample.to_le_bytes());
        }
        std::fs::write(&path, wav).expect("write wav");

        let (duration_ms, decoded_samples) = decode_all(&path).expect("decode wav");
        assert_eq!(duration_ms, 100);
        assert_eq!(decoded_samples, 4_800);
    }
}
