use super::*;
use std::collections::{HashMap, VecDeque};
use tokio::{
    sync::{Mutex, Notify, watch},
    time::Instant,
};
use tokio_util::sync::CancellationToken;

const MAX_PENDING: usize = 24;
const MAX_CACHE: usize = 64;
const MAX_CACHE_BYTES: usize = 8 * 1024 * 1024;
type Sender = watch::Sender<Option<Outcome>>;
struct Pending {
    request: Request,
    priority: Priority,
    sender: Sender,
}
struct Cached {
    outcome: Outcome,
    expires: Instant,
    weight: usize,
}
#[derive(Default)]
struct State {
    cache: HashMap<Request, Cached>,
    cache_bytes: usize,
    lru: VecDeque<Request>,
    queue: Vec<Pending>,
    active: Option<(Request, Sender)>,
}
impl State {
    fn remove_cache(&mut self, key: &Request) {
        if let Some(entry) = self.cache.remove(key) {
            self.cache_bytes = self.cache_bytes.saturating_sub(entry.weight);
        }
        self.lru.retain(|candidate| candidate != key);
    }
    fn insert_cache(&mut self, key: Request, outcome: Outcome, ttl: Duration) {
        let weight = cache_weight(&key, &outcome);
        if weight > MAX_CACHE_BYTES {
            return;
        }
        self.remove_cache(&key);
        self.cache_bytes += weight;
        self.lru.push_back(key.clone());
        self.cache.insert(
            key,
            Cached {
                outcome,
                expires: Instant::now() + ttl,
                weight,
            },
        );
        while self.cache.len() > MAX_CACHE || self.cache_bytes > MAX_CACHE_BYTES {
            let Some(old) = self.lru.pop_front() else {
                break;
            };
            self.remove_cache(&old);
        }
    }
}
fn cache_weight(key: &Request, outcome: &Outcome) -> usize {
    let opt = |value: &Option<String>| value.as_ref().map_or(0, String::len);
    let key_bytes = match key {
        Request::Lyrics(q) | Request::LyricsCandidates(q) | Request::Recording(q) => {
            q.title.len() + q.artist.len() + opt(&q.album)
        }
        Request::Commons(file) => file.as_str().len(),
        _ => 32,
    };
    let Ok(Some(value)) = outcome else {
        return key_bytes + 512;
    };
    let data_bytes = match &value.data {
        Data::Lyrics(data) => opt(&data.plain) + opt(&data.synced),
        Data::LyricsCandidates(candidates) => candidates
            .iter()
            .map(|c| {
                512 + c.title.len()
                    + c.artist.len()
                    + opt(&c.album)
                    + opt(&c.lyrics.plain)
                    + opt(&c.lyrics.synced)
                    + c.source.url.len()
                    + c.source.attribution.len()
                    + opt(&c.source.license)
            })
            .sum(),
        Data::Recording(data) => data.title.len() + data.artist.len(),
        Data::Artist(data) => data.name.len() + opt(&data.disambiguation) + opt(&data.country),
        Data::Cover { bytes, mime } => bytes.len() + mime.len(),
        Data::Wikidata(data) => {
            opt(&data.label)
                + opt(&data.description)
                + data.commons_file.as_ref().map_or(0, |f| f.as_str().len())
        }
        Data::Commons(data) => {
            data.bytes.len()
                + data.mime.len()
                + data.description_url.len()
                + opt(&data.author)
                + opt(&data.license)
                + opt(&data.license_url)
        }
    };
    512 + key_bytes
        + data_bytes
        + value.source.url.len()
        + value.source.attribution.len()
        + opt(&value.source.license)
}
struct Inner {
    config: Config,
    state: Mutex<State>,
    notify: Notify,
    cancel: CancellationToken,
    transport: Arc<dyn Transport>,
}
/// A single profile owns this session. Share via Arc, drop on profile switch.
/// No batch or library-wide scanning API. One active job, bounded pending queue.
pub struct Session {
    inner: Arc<Inner>,
}
impl Session {
    pub fn new(config: Config, transport: Arc<dyn Transport>) -> Result<Self, Error> {
        let handle =
            tokio::runtime::Handle::try_current().map_err(|_| Error::RuntimeUnavailable)?;
        Ok(Self::with_runtime(config, transport, &handle))
    }
    pub fn with_runtime(
        config: Config,
        transport: Arc<dyn Transport>,
        handle: &tokio::runtime::Handle,
    ) -> Self {
        let inner = Arc::new(Inner {
            config,
            state: Mutex::new(State::default()),
            notify: Notify::new(),
            cancel: CancellationToken::new(),
            transport,
        });
        handle.spawn(run(Arc::clone(&inner)));
        Self { inner }
    }
    pub fn close(&self) {
        self.inner.cancel.cancel();
    }
    pub async fn lookup(&self, request: Request, priority: Priority) -> Outcome {
        let inner = &self.inner;
        if inner.cancel.is_cancelled() {
            return Err(Error::Closed);
        }
        if !inner.config.enabled.contains(&request.provider()) {
            return Err(Error::Disabled);
        }
        let mut receiver = {
            let mut state = inner.state.lock().await;
            if inner.cancel.is_cancelled() {
                return Err(Error::Closed);
            }
            if let Some(cached) = state.cache.get(&request)
                && cached.expires > Instant::now()
            {
                let outcome = cached.outcome.clone();
                state.lru.retain(|key| key != &request);
                state.lru.push_back(request.clone());
                return outcome;
            }
            state.remove_cache(&request);
            state.queue.retain(|job| job.sender.receiver_count() > 0);
            if let Some((key, sender)) = &state.active {
                if key == &request {
                    Some(sender.subscribe())
                } else {
                    None
                }
            } else {
                None
            }
            .or_else(|| {
                state
                    .queue
                    .iter_mut()
                    .find(|job| job.request == request)
                    .map(|job| {
                        job.priority = job.priority.max(priority);
                        job.sender.subscribe()
                    })
            })
            .map_or_else(
                || {
                    // Reserve six slots for the current track; page and visible jobs cannot fill them.
                    let cap = match priority {
                        Priority::Visible => 12,
                        Priority::Page => 18,
                        Priority::Current => MAX_PENDING,
                    };
                    if state.queue.len() >= cap {
                        return Err(Error::Busy);
                    }
                    let (sender, receiver) = watch::channel(None);
                    state.queue.push(Pending {
                        request,
                        priority,
                        sender,
                    });
                    inner.notify.notify_one();
                    Ok(receiver)
                },
                Ok,
            )?
        };
        loop {
            if inner.cancel.is_cancelled() {
                return Err(Error::Closed);
            }
            if let Some(result) = receiver.borrow_and_update().clone() {
                return result;
            }
            tokio::select! {
                biased;
                _ = inner.cancel.cancelled() => return Err(Error::Closed),
                changed = receiver.changed() => if changed.is_err() { return Err(Error::Closed); },
            }
        }
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        self.close();
    }
}
async fn run(inner: Arc<Inner>) {
    loop {
        if inner.cancel.is_cancelled() {
            break;
        }
        let pending = {
            let mut state = inner.state.lock().await;
            // Remove work whose callers disappeared before it started.
            state.queue.retain(|job| job.sender.receiver_count() > 0);
            let best = state
                .queue
                .iter()
                .enumerate()
                .max_by_key(|(i, job)| (job.priority, std::cmp::Reverse(*i)))
                .map(|(i, _)| i);
            best.map(|i| {
                let job = state.queue.remove(i);
                state.active = Some((job.request.clone(), job.sender.clone()));
                job
            })
        };
        let Some(job) = pending else {
            tokio::select! { _ = inner.cancel.cancelled() => break, _ = inner.notify.notified() => {} }
            continue;
        };
        let outcome = tokio::select! {
            biased;
            _ = inner.cancel.cancelled() => break,
            _ = job.sender.closed() => Err(Error::Cancelled),
            result = inner.transport.fetch(job.request.clone()) => result,
        };
        let mut state = inner.state.lock().await;
        state.active = None;
        // Only confirmed positives and confirmed absence are cached. Never cache throttling/network/errors.
        if let Ok(value) = &outcome {
            let ttl = if value.is_some() {
                inner.config.positive_ttl
            } else {
                inner.config.negative_ttl
            };
            let ttl = ttl.min(Duration::from_secs(7 * 86400));
            state.insert_cache(job.request, outcome.clone(), ttl);
        }
        job.sender.send_replace(Some(outcome));
    }
    let mut state = inner.state.lock().await;
    *state = State::default();
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        future::poll_fn,
        pin::{Pin, pin},
        sync::atomic::{AtomicUsize, Ordering},
        task::Poll,
    };
    use tokio::sync::{Semaphore, mpsc};
    struct Controlled {
        starts: mpsc::UnboundedSender<Request>,
        permits: Semaphore,
        result: Outcome,
    }
    impl Transport for Controlled {
        fn fetch(&self, request: Request) -> Pin<Box<dyn Future<Output = Outcome> + Send + '_>> {
            Box::pin(async move {
                self.starts.send(request).map_err(|_| Error::Closed)?;
                self.permits
                    .acquire()
                    .await
                    .map_err(|_| Error::Closed)?
                    .forget();
                self.result.clone()
            })
        }
    }
    fn controlled() -> (Arc<Controlled>, mpsc::UnboundedReceiver<Request>) {
        let (starts, receiver) = mpsc::unbounded_channel();
        (
            Arc::new(Controlled {
                starts,
                permits: Semaphore::new(0),
                result: Ok(None),
            }),
            receiver,
        )
    }
    fn config() -> Config {
        Config {
            enabled: HashSet::from([Provider::Lrclib]),
            positive_ttl: Duration::from_secs(20),
            negative_ttl: Duration::from_secs(10),
        }
    }
    fn request(title: &str) -> Result<Request, Error> {
        Ok(Request::Lyrics(TrackQuery::new(
            title, "Artist", None, 120,
        )?))
    }
    async fn pending(f: Pin<&mut impl Future<Output = Outcome>>) {
        let mut f = f;
        poll_fn(|cx| {
            assert!(f.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
    }
    async fn started(rx: &mut mpsc::UnboundedReceiver<Request>) -> Result<Request, Error> {
        tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .map_err(|_| Error::Network)?
            .ok_or(Error::Closed)
    }

    #[tokio::test]
    async fn concurrent_identical_requests_use_one_provider_call() -> Result<(), Error> {
        let (transport, mut rx) = controlled();
        let session = Session::new(config(), transport.clone())?;
        let key = request("Track")?;
        let mut first = pin!(session.lookup(key.clone(), Priority::Visible));
        pending(first.as_mut()).await;
        assert_eq!(started(&mut rx).await?, key);
        let mut second = pin!(session.lookup(key.clone(), Priority::Current));
        pending(second.as_mut()).await;
        transport.permits.add_permits(1);
        assert_eq!(first.await?, None);
        assert_eq!(second.await?, None);
        assert_eq!(session.lookup(key, Priority::Current).await?, None);
        assert!(rx.try_recv().is_err());
        Ok(())
    }

    #[tokio::test]
    async fn current_and_page_priority_and_coalescing_promotion() -> Result<(), Error> {
        let (transport, mut rx) = controlled();
        let session = Session::new(config(), transport.clone())?;
        let a = request("Active")?;
        let b = request("Visible")?;
        let c = request("Page")?;
        let d = request("Promoted")?;
        let mut a_call = pin!(session.lookup(a.clone(), Priority::Visible));
        pending(a_call.as_mut()).await;
        assert_eq!(started(&mut rx).await?, a);
        let mut b_call = pin!(session.lookup(b.clone(), Priority::Visible));
        let mut c_call = pin!(session.lookup(c.clone(), Priority::Page));
        let mut d_call = pin!(session.lookup(d.clone(), Priority::Visible));
        let mut promoted = pin!(session.lookup(d.clone(), Priority::Current));
        pending(b_call.as_mut()).await;
        pending(c_call.as_mut()).await;
        pending(d_call.as_mut()).await;
        pending(promoted.as_mut()).await;
        transport.permits.add_permits(1);
        assert_eq!(a_call.await?, None);
        assert_eq!(started(&mut rx).await?, d);
        transport.permits.add_permits(1);
        assert_eq!(d_call.await?, None);
        assert_eq!(promoted.await?, None);
        assert_eq!(started(&mut rx).await?, c);
        transport.permits.add_permits(1);
        assert_eq!(c_call.await?, None);
        assert_eq!(started(&mut rx).await?, b);
        transport.permits.add_permits(1);
        assert_eq!(b_call.await?, None);
        assert!(rx.try_recv().is_err());
        Ok(())
    }

    #[tokio::test]
    async fn queue_reserves_capacity_and_drops_abandoned_jobs() -> Result<(), Error> {
        let (transport, mut rx) = controlled();
        let session = Session::new(config(), transport.clone())?;
        let mut active = pin!(session.lookup(request("Active")?, Priority::Visible));
        pending(active.as_mut()).await;
        let _ = started(&mut rx).await?;
        let mut visible = Vec::new();
        for i in 0..12 {
            let mut f =
                Box::pin(session.lookup(request(&format!("Visible {i}"))?, Priority::Visible));
            pending(f.as_mut()).await;
            visible.push(f);
        }
        assert_eq!(
            session
                .lookup(request("Excess visible")?, Priority::Visible)
                .await,
            Err(Error::Busy)
        );
        let mut page = Vec::new();
        for i in 0..6 {
            let mut f = Box::pin(session.lookup(request(&format!("Page {i}"))?, Priority::Page));
            pending(f.as_mut()).await;
            page.push(f);
        }
        assert_eq!(
            session
                .lookup(request("Excess page")?, Priority::Page)
                .await,
            Err(Error::Busy)
        );
        let mut current = Vec::new();
        for i in 0..6 {
            let mut f =
                Box::pin(session.lookup(request(&format!("Current {i}"))?, Priority::Current));
            pending(f.as_mut()).await;
            current.push(f);
        }
        assert_eq!(
            session
                .lookup(request("Excess current")?, Priority::Current)
                .await,
            Err(Error::Busy)
        );
        drop(visible);
        drop(page);
        drop(current);
        let key = request("Only remaining")?;
        let mut survivor = pin!(session.lookup(key.clone(), Priority::Current));
        pending(survivor.as_mut()).await;
        transport.permits.add_permits(1);
        assert_eq!(active.await?, None);
        assert_eq!(started(&mut rx).await?, key);
        transport.permits.add_permits(1);
        assert_eq!(survivor.await?, None);
        assert!(rx.try_recv().is_err());
        Ok(())
    }

    struct Immediate {
        count: AtomicUsize,
        result: Outcome,
    }
    impl Transport for Immediate {
        fn fetch(&self, _request: Request) -> Pin<Box<dyn Future<Output = Outcome> + Send + '_>> {
            Box::pin(async move {
                self.count.fetch_add(1, Ordering::Relaxed);
                self.result.clone()
            })
        }
    }
    fn positive() -> Outcome {
        Ok(Some(Arc::new(Match {
            source: Source {
                provider: Provider::Lrclib,
                url: "https://lrclib.net/api/get/1".into(),
                attribution: "LRCLIB".into(),
                license: None,
            },
            data: Data::Lyrics(Lyrics {
                plain: Some("test".into()),
                synced: None,
                instrumental: false,
            }),
        })))
    }

    #[tokio::test]
    async fn cache_evicts_by_payload_budget_and_count() -> Result<(), Error> {
        let mut state = State::default();
        let ttl = Duration::from_secs(60);
        let data = Ok(Some(Arc::new(Match {
            source: Source {
                provider: Provider::CoverArtArchive,
                url: "https://coverartarchive.org".into(),
                attribution: "CAA".into(),
                license: None,
            },
            data: Data::Cover {
                bytes: vec![0; 2 * 1024 * 1024],
                mime: "image/png".into(),
            },
        })));
        for n in 0..8 {
            state.insert_cache(request(&format!("Track {n}"))?, data.clone(), ttl);
        }
        assert!(state.cache_bytes <= MAX_CACHE_BYTES);
        assert_eq!(state.cache.len(), 3);
        assert!(!state.cache.contains_key(&request("Track 0")?));
        for n in 0..100 {
            state.insert_cache(request(&format!("Miss {n}"))?, Ok(None), ttl);
        }
        assert_eq!(state.cache.len(), MAX_CACHE);
        assert!(state.cache_bytes <= MAX_CACHE_BYTES);
        assert!(state.cache.contains_key(&request("Miss 99")?));
        assert!(!state.cache.contains_key(&request("Miss 0")?));
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn positive_and_negative_ttl_expire_errors_are_not_cached() -> Result<(), Error> {
        for (result, ttl) in [(positive(), 20), (Ok(None), 10)] {
            let transport = Arc::new(Immediate {
                count: AtomicUsize::new(0),
                result: result.clone(),
            });
            let session = Session::new(config(), transport.clone())?;
            let key = request("Track")?;
            assert_eq!(session.lookup(key.clone(), Priority::Current).await, result);
            tokio::time::advance(Duration::from_secs(ttl - 1)).await;
            assert_eq!(session.lookup(key.clone(), Priority::Current).await, result);
            assert_eq!(transport.count.load(Ordering::Relaxed), 1);
            tokio::time::advance(Duration::from_secs(1)).await;
            assert_eq!(session.lookup(key, Priority::Current).await, result);
            assert_eq!(transport.count.load(Ordering::Relaxed), 2);
        }
        for error in [
            Error::RateLimited,
            Error::Network,
            Error::InvalidResponse,
            Error::Ambiguous,
        ] {
            let transport = Arc::new(Immediate {
                count: AtomicUsize::new(0),
                result: Err(error.clone()),
            });
            let session = Session::new(config(), transport.clone())?;
            let key = request("Track")?;
            assert_eq!(
                session.lookup(key.clone(), Priority::Current).await,
                Err(error.clone())
            );
            assert_eq!(session.lookup(key, Priority::Current).await, Err(error));
            assert_eq!(transport.count.load(Ordering::Relaxed), 2);
        }
        Ok(())
    }

    #[tokio::test]
    async fn sessions_are_isolated_disabled_and_close_cancels_active_and_pending()
    -> Result<(), Error> {
        let transport = Arc::new(Immediate {
            count: AtomicUsize::new(0),
            result: positive(),
        });
        let disabled = Session::new(Config::default(), transport.clone())?;
        let key = request("Track")?;
        assert_eq!(
            disabled.lookup(key.clone(), Priority::Current).await,
            Err(Error::Disabled)
        );
        assert_eq!(transport.count.load(Ordering::Relaxed), 0);
        let old = Session::new(config(), transport.clone())?;
        let new = Session::new(config(), transport.clone())?;
        assert_eq!(old.lookup(key.clone(), Priority::Current).await, positive());
        assert_eq!(new.lookup(key.clone(), Priority::Current).await, positive());
        assert_eq!(transport.count.load(Ordering::Relaxed), 2);
        old.close();
        assert_eq!(
            old.lookup(key.clone(), Priority::Current).await,
            Err(Error::Closed)
        );
        assert_eq!(new.lookup(key, Priority::Current).await, positive());
        let (blocked, mut rx) = controlled();
        let closing = Session::new(config(), blocked.clone())?;
        let mut in_flight = pin!(closing.lookup(request("Active")?, Priority::Current));
        pending(in_flight.as_mut()).await;
        let _ = started(&mut rx).await?;
        let mut queued = pin!(closing.lookup(request("Queued")?, Priority::Current));
        pending(queued.as_mut()).await;
        closing.close();
        assert_eq!(in_flight.await, Err(Error::Closed));
        assert_eq!(queued.await, Err(Error::Closed));
        blocked.permits.add_permits(2);
        tokio::task::yield_now().await;
        assert!(rx.try_recv().is_err());
        Ok(())
    }
}
