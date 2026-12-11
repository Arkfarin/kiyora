//! Monotonic device-local sleep timer. No wall-clock dependency.
use serde::{Deserialize, Serialize};
use std::time::{Duration, Instant};
pub const MAX_SLEEP_TIMER: Duration = Duration::from_secs(24 * 60 * 60);
#[derive(
    Debug, Default, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema,
)]
pub struct SleepTimerState {
    pub remaining_ms: u64,
    pub active: bool,
    pub expired: bool,
    #[serde(default)]
    pub end_of_track: bool,
}
#[derive(Default)]
pub(crate) struct SleepTimer {
    deadline: Option<Instant>,
    expired: bool,
    end_of_track: bool,
}
impl SleepTimer {
    pub(crate) fn set(&mut self, now: Instant, duration: Duration) {
        self.deadline = now.checked_add(duration);
        self.expired = false;
        self.end_of_track = false;
    }
    pub(crate) fn set_end(&mut self) {
        self.deadline = None;
        self.expired = false;
        self.end_of_track = true;
    }
    pub(crate) fn is_end(&self) -> bool {
        self.end_of_track
    }
    pub(crate) fn expire_end(&mut self) {
        if self.end_of_track {
            self.expired = true;
        }
    }
    pub(crate) fn cancel(&mut self) {
        self.deadline = None;
        self.expired = false;
        self.end_of_track = false;
    }
    pub(crate) fn tick(&mut self, now: Instant) -> bool {
        if self.deadline.is_some_and(|d| now >= d) {
            self.deadline = None;
            self.expired = true;
            true
        } else {
            false
        }
    }
    pub(crate) fn state(&self, now: Instant) -> SleepTimerState {
        SleepTimerState {
            remaining_ms: self.deadline.map_or(0, |d| {
                u64::try_from(d.saturating_duration_since(now).as_millis()).unwrap_or(u64::MAX)
            }),
            active: self.deadline.is_some() || (self.end_of_track && !self.expired),
            expired: self.expired,
            end_of_track: self.end_of_track,
        }
    }
    pub(crate) fn wait(&self, now: Instant, max: Duration) -> Duration {
        self.deadline
            .map_or(max, |d| d.saturating_duration_since(now).min(max))
    }

    /// None means the control worker can block until a command arrives.
    /// Timer mutation sends TimerChanged to wake the worker immediately.
    pub(crate) fn deadline_wait(&self, now: Instant) -> Option<Duration> {
        self.deadline.map(|d| d.saturating_duration_since(now))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn monotonic_expiry_is_once_and_replace_cancel_safe() {
        let now = Instant::now();
        let mut t = SleepTimer::default();
        t.set(now, Duration::from_secs(3));
        assert_eq!(t.deadline_wait(now), Some(Duration::from_secs(3)));
        assert_eq!(t.state(now).remaining_ms, 3000);
        assert!(!t.tick(now + Duration::from_secs(2)));
        t.set(now + Duration::from_secs(2), Duration::from_secs(5));
        assert!(!t.tick(now + Duration::from_secs(3)));
        assert!(t.tick(now + Duration::from_secs(7)));
        assert!(!t.tick(now + Duration::from_secs(8)));
        assert!(t.state(now).expired);
        t.cancel();
        assert_eq!(t.state(now), SleepTimerState::default());
        assert_eq!(t.deadline_wait(now), None);
    }
}
