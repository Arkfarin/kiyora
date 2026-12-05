use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;
use vault_core::{ApiError, ErrorCode};

static RAISE: AtomicBool = AtomicBool::new(false);
static RAISE_NOTIFY: OnceLock<Notify> = OnceLock::new();
pub(crate) struct Host {
    window: Option<usize>,
}
impl Host {
    pub(crate) fn new(window: Option<u64>) -> Result<Self, ApiError> {
        let window = window
            .map(usize::try_from)
            .transpose()
            .map_err(|_| ApiError::new(ErrorCode::InvalidInput))?;
        #[cfg(target_os = "windows")]
        if window.is_none_or(|v| v == 0) {
            return Err(ApiError::new(ErrorCode::NativeUnavailable));
        }
        RAISE.store(false, Ordering::Release);
        Ok(Self { window })
    }
}
impl kiyora_desktop_media::DesktopHost for Host {
    fn window_handle(&self) -> Option<usize> {
        self.window
    }
    fn raise(&self) {
        RAISE.store(true, Ordering::Release);
        RAISE_NOTIFY.get_or_init(Notify::new).notify_one();
    }
}
pub(crate) async fn wait_raise(cancel: &CancellationToken) -> bool {
    let notify = RAISE_NOTIFY.get_or_init(Notify::new);
    loop {
        // Register before checking the flag. This closes the gap between
        // checking the request and waiting for the wakeup.
        let notified = notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if RAISE.swap(false, Ordering::AcqRel) {
            return true;
        }
        tokio::select! {
            _ = cancel.cancelled() => return false,
            _ = &mut notified => {},
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kiyora_desktop_media::DesktopHost;

    #[tokio::test]
    async fn request_is_consumed_once_and_cancelled_wait_never_polls() {
        let host = Host::new(None).unwrap();
        let token = CancellationToken::new();
        host.raise();
        assert!(wait_raise(&token).await);
        let waiter = wait_raise(&token);
        tokio::pin!(waiter);
        assert!(
            tokio::time::timeout(std::time::Duration::from_millis(15), &mut waiter)
                .await
                .is_err()
        );
        token.cancel();
        assert!(!waiter.await);
        let token = CancellationToken::new();
        host.raise();
        assert!(wait_raise(&token).await);
    }
}
