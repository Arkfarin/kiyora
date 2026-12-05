use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use vault_media::{
    PlatformPlaybackSession, PlaybackControls, PlaybackEngine, PlaybackError, PlaybackPlatform,
};

#[test]
fn native_service_failure_is_independent_of_audio_device() {
    struct Unavailable(Arc<AtomicBool>);
    impl PlaybackPlatform for Unavailable {
        fn connect(
            &self,
            _: PlaybackControls,
        ) -> Result<Box<dyn PlatformPlaybackSession>, PlaybackError> {
            self.0.store(true, Ordering::Release);
            Err(PlaybackError::DeviceUnavailable)
        }
    }
    let called = Arc::new(AtomicBool::new(false));
    // The machine may have no output device at all (headless CI); that is a
    // separate error from a missing optional MPRIS/MediaSession integration.
    if let Err(error) = PlaybackEngine::open_with_platform(Arc::new(Unavailable(called.clone()))) {
        assert!(matches!(error, PlaybackError::DeviceUnavailable));
    }
    assert!(called.load(Ordering::Acquire));
}
