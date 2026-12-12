use crate::*;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    time::Duration,
};
use tokio::sync::watch;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;
use vault_domain::{ChatId, MessageId, UserId};
use vault_protocol::{Record, VaultInit};

#[derive(Debug, Clone, Serialize, Deserialize, schemars::JsonSchema)]
pub struct VaultCandidate {
    /// All candidates passed the existing protocol decoder for this version.
    pub protocol: u32,
    pub channel: ChannelInfo,
    pub init: VaultInit,
    #[schemars(with = "String")]
    pub init_message_id: MessageId,
}

/// Bounded reverse scan that never treats short pages or numerical gaps as EOF.
pub async fn scan_history<T: Telegram>(
    transport: &T,
    chat: ChatId,
    after: i64,
    through: Option<MessageId>,
    max_records: usize,
    cancel: &CancellationToken,
) -> Result<Vec<RemoteMessage>, TelegramError> {
    let mut before = None;
    let mut records = BTreeMap::new();
    loop {
        if cancel.is_cancelled() {
            return Err(TelegramError::Cancelled);
        }
        let page = transport.history(chat, before, 100, cancel).await?;
        if page.is_empty() {
            break;
        }
        let next = page
            .iter()
            .map(|m| m.id)
            .min()
            .ok_or(TelegramError::IncompleteHistory)?;
        if before.is_some_and(|last| next >= last) {
            return Err(TelegramError::IncompleteHistory);
        }
        for message in page {
            if message.chat_id != chat || before.is_some_and(|last| message.id >= last) {
                return Err(TelegramError::IncompleteHistory);
            }
            if message.id.get() > after && through.is_none_or(|end| message.id <= end) {
                if let Some(old) = records.insert(message.id, message.clone())
                    && old != message
                {
                    return Err(TelegramError::IncompleteHistory);
                }
                if records.len() > max_records {
                    return Err(TelegramError::IncompleteHistory);
                }
            }
        }
        if next.get() <= after {
            break;
        }
        before = Some(next);
    }
    Ok(records.into_values().collect())
}

/// A saved marker is only a lookup hint. Its message and account are revalidated.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub struct SavedVault {
    pub chat_id: ChatId,
    pub vault_id: Uuid,
    pub owner_id: UserId,
    pub init_message_id: Option<MessageId>,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct DiscoveryOptions {
    pub deep: bool,
    pub saved: Option<SavedVault>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DiscoveryStats {
    pub tdlib_requests: u64,
    pub chats_enumerated: usize,
    pub candidates_found: usize,
    pub channels_inspected: usize,
    pub candidates_validated: usize,
    pub history_messages: usize,
    pub vaults_found: usize,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DiscoveryPhase {
    #[default]
    Saved,
    Search,
    Validate,
    Deep,
    Finished,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DiscoveryProgress {
    pub phase: DiscoveryPhase,
    pub stats: DiscoveryStats,
    pub query: Option<String>,
    pub current_chat: Option<ChatId>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveryDiagnostic {
    pub chat_id: Option<ChatId>,
    pub error: TelegramError,
}

/// `complete` refers only to the requested search scope, never to all Telegram.
/// Partial results are retained on cancellation, rate limiting and timeouts.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveryReport {
    pub candidates: Vec<VaultCandidate>,
    pub stats: DiscoveryStats,
    pub complete: bool,
    pub diagnostics: Vec<DiscoveryDiagnostic>,
    pub failure: Option<TelegramError>,
}

const DEFAULT_VAULT_TITLE: &str = "Kiyora Music Vault";
const BRAND_QUERY: &str = "Kiyora";
const SEARCH_LIMIT: usize = 20;
const MAX_CANDIDATES: usize = 40;
const FAST_HISTORY_PAGES: usize = 3;
const DEEP_HISTORY_PAGES: usize = 1000;
const MAX_DEEP_CHATS: usize = 20_000;
const MAX_LOAD_PAGES: usize = 1000;
const BOUNDED_LOAD_PAGES: usize = 32;
const BOUNDED_CHAT_LIMIT: usize = 400;
const FAST_DEADLINE: Duration = Duration::from_secs(120);
const DEEP_DEADLINE: Duration = Duration::from_secs(900);
const FAST_CANDIDATE_DEADLINE: Duration = Duration::from_secs(30);
const DEEP_CANDIDATE_DEADLINE: Duration = Duration::from_secs(120);

/// Manual attach also stays bounded; only explicit deep discovery reads a full
/// legacy history. Discovery never grants ONLINE_READY: sync still audits it.
pub async fn inspect_vault<T: Telegram>(
    transport: &T,
    chat: ChatId,
    owner: UserId,
    expected: Option<Uuid>,
    cancel: &CancellationToken,
) -> Result<VaultCandidate, TelegramError> {
    inspect_vault_with_hint(transport, chat, owner, expected, None, cancel).await
}

pub async fn inspect_vault_with_hint<T: Telegram>(
    transport: &T,
    chat: ChatId,
    owner: UserId,
    expected: Option<Uuid>,
    known_message: Option<MessageId>,
    cancel: &CancellationToken,
) -> Result<VaultCandidate, TelegramError> {
    tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(TelegramError::Cancelled),
        result = tokio::time::timeout(FAST_CANDIDATE_DEADLINE, async {
            let channel = transport.verify_channel(chat, owner, cancel).await?;
            inspect_verified_vault(transport, channel, expected, known_message, false, cancel, &mut |_| {}).await
        }) => result.map_err(|_| TelegramError::Timeout)?,
    }
}

fn marker(
    channel: &ChannelInfo,
    message: RemoteMessage,
    expected: Option<Uuid>,
) -> Result<Option<VaultCandidate>, TelegramError> {
    let Some(Record::Init(init)) = message.record()? else {
        return Ok(None);
    };
    if message.chat_id != channel.chat_id
        || message.content != MessageContent::Text
        || init.owner_telegram_user_id != channel.owner_id
        || expected.is_some_and(|id| init.vault_id != id)
    {
        return Err(TelegramError::InvalidVault);
    }
    Ok(Some(VaultCandidate {
        protocol: vault_protocol::PROTOCOL,
        channel: channel.clone(),
        init,
        init_message_id: message.id,
    }))
}

async fn inspect_verified_vault<T: Telegram>(
    transport: &T,
    channel: ChannelInfo,
    expected: Option<Uuid>,
    known_message: Option<MessageId>,
    deep: bool,
    cancel: &CancellationToken,
    progress: &mut (impl FnMut(usize) + Send),
) -> Result<VaultCandidate, TelegramError> {
    let chat = channel.chat_id;
    if let Some(id) = known_message
        && let Some(message) = transport.message(chat, id, cancel).await?
        && let Some(candidate) = marker(&channel, message, expected)?
    {
        return Ok(candidate);
    }
    if let Some(message) = transport.pinned_message(chat, cancel).await?
        && let Some(candidate) = marker(&channel, message, expected)?
    {
        return Ok(candidate);
    }
    if let Some(message) = transport.init_hint(chat, cancel).await?
        && let Some(candidate) = marker(&channel, message, expected)?
    {
        return Ok(candidate);
    }
    let mut before = None;
    let mut found: Option<VaultCandidate> = None;
    let mut vault_ids = BTreeSet::new();
    for _ in 0..if deep {
        DEEP_HISTORY_PAGES
    } else {
        FAST_HISTORY_PAGES
    } {
        let page = transport.history(chat, before, 100, cancel).await?;
        progress(page.len());
        if page.is_empty() {
            return found.ok_or(TelegramError::InvalidVault);
        }
        let next = page
            .iter()
            .map(|m| m.id)
            .min()
            .ok_or(TelegramError::IncompleteHistory)?;
        if before.is_some_and(|last| next >= last) {
            return Err(TelegramError::IncompleteHistory);
        }
        for message in page {
            if message.chat_id != chat || before.is_some_and(|last| message.id >= last) {
                return Err(TelegramError::IncompleteHistory);
            }
            if let Some(record) = message.record()? {
                vault_ids.insert(record.vault_id());
                if vault_ids.len() > 1 || expected.is_some_and(|id| record.vault_id() != id) {
                    return Err(TelegramError::InvalidVault);
                }
            }
            if let Some(candidate) = marker(&channel, message, expected)? {
                if found.is_some() {
                    return Err(TelegramError::InvalidVault);
                }
                found = Some(candidate);
            }
        }
        before = Some(next);
    }
    // No claim of absence, or uniqueness, when the bound cut off the scan.
    Err(TelegramError::IncompleteHistory)
}

fn title_matches(title: &str, owner: UserId) -> bool {
    if title.trim().eq_ignore_ascii_case(DEFAULT_VAULT_TITLE) {
        return true;
    }
    // TDLib does token/prefix matching. Accept case and separator variations but
    // never let owner 42 match 420; a suffix such as .backup is allowed.
    let words = title
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>();
    words.len() >= 2
        && words[0].eq_ignore_ascii_case("kiyora")
        && (words[1] == owner.to_string()
            || words[1].eq_ignore_ascii_case("vault")
            || words[1].eq_ignore_ascii_case("valut")
            || (words[1].eq_ignore_ascii_case("music")
                && words
                    .get(2)
                    .is_some_and(|word| word.eq_ignore_ascii_case("vault"))))
}

struct DiscoveryRun<'a> {
    transport: &'a TdTransport,
    owner: UserId,
    options: DiscoveryOptions,
    bounded: bool,
    progress: Option<&'a watch::Sender<DiscoveryProgress>>,
    state: DiscoveryProgress,
    report: DiscoveryReport,
    visited: BTreeSet<ChatId>,
}
impl DiscoveryRun<'_> {
    fn publish(&self) {
        if let Some(tx) = self.progress {
            let mut state = self.state.clone();
            state.stats.tdlib_requests = self.transport.client().request_count();
            tx.send_replace(state);
        }
    }
    fn diagnostic(&mut self, chat_id: Option<ChatId>, error: TelegramError) {
        if matches!(
            error,
            TelegramError::IncompleteHistory
                | TelegramError::Timeout
                | TelegramError::Protocol
                | TelegramError::InvalidResponse
                | TelegramError::Request { .. }
        ) {
            self.report.complete = false;
        }
        self.report
            .diagnostics
            .push(DiscoveryDiagnostic { chat_id, error });
    }
    async fn check(
        &mut self,
        chat: ChatId,
        saved: Option<SavedVault>,
        marker_hint: Option<MessageId>,
        filter_title: bool,
        cancel: &CancellationToken,
    ) -> Result<(), TelegramError> {
        if !self.visited.insert(chat) {
            return Ok(());
        }
        self.state.current_chat = Some(chat);
        self.publish();
        let timeout = if self.options.deep {
            DEEP_CANDIDATE_DEADLINE
        } else {
            FAST_CANDIDATE_DEADLINE
        };
        let result = tokio::time::timeout(timeout, async {
            let client = self.transport.client();
            let info = client
                .read(json!({"@type":"getChat","chat_id":chat.get()}), cancel)
                .await?;
            if info["type"]["@type"] != "chatTypeSupergroup"
                || info["type"]["is_channel"] != true
                || integer(&info["message_auto_delete_time"])? != 0
            {
                return Err(TelegramError::UnsafeChannel);
            }
            if filter_title
                && !title_matches(
                    info["title"]
                        .as_str()
                        .ok_or(TelegramError::InvalidResponse)?,
                    self.owner,
                )
            {
                // A renamed channel returned by username search can still be
                // checked by the later title-independent deep enumeration.
                self.visited.remove(&chat);
                return Err(TelegramError::UnsafeChannel);
            }
            self.state.stats.channels_inspected += 1;
            self.publish();
            let group_id = integer(&info["type"]["supergroup_id"])?;
            let group = client
                .read(
                    json!({"@type":"getSupergroup","supergroup_id":group_id}),
                    cancel,
                )
                .await?;
            // Reject ordinary members/admins before full info or any history.
            if group["status"]["@type"] != "chatMemberStatusCreator"
                || group["status"]["is_member"] != true
            {
                return Err(TelegramError::UnsafeChannel);
            }
            let full = client
                .read(
                    json!({"@type":"getSupergroupFullInfo","supergroup_id":group_id}),
                    cancel,
                )
                .await?;
            let channel = validate_channel(&info, &group, &full, chat, self.owner)?;
            self.state.phase = DiscoveryPhase::Validate;
            self.publish();
            let candidate = inspect_verified_vault(
                self.transport,
                channel,
                saved.map(|s| s.vault_id),
                saved.and_then(|s| s.init_message_id).or(marker_hint),
                self.options.deep,
                cancel,
                &mut |count| {
                    self.state.stats.history_messages += count;
                    self.publish();
                },
            )
            .await;
            self.state.stats.candidates_validated += 1;
            candidate
        })
        .await
        .unwrap_or(Err(TelegramError::Timeout));
        match result {
            Ok(candidate) => {
                self.report.candidates.push(candidate);
                self.state.stats.vaults_found = self.report.candidates.len();
            }
            Err(
                error @ (TelegramError::UnsafeChannel
                | TelegramError::InvalidVault
                | TelegramError::Protocol
                | TelegramError::IncompleteHistory
                | TelegramError::Timeout
                | TelegramError::InvalidResponse
                | TelegramError::Request {
                    code: 400 | 403 | 404,
                }),
            ) => {
                // Do not flood deep output with ordinary personal chats/groups.
                if !matches!(error, TelegramError::UnsafeChannel) || saved.is_some() {
                    self.diagnostic(Some(chat), error);
                }
            }
            Err(error) => return Err(error),
        }
        self.publish();
        Ok(())
    }
    async fn run(&mut self, cancel: &CancellationToken) -> Result<(), TelegramError> {
        self.publish();
        let me = self
            .transport
            .client()
            .read(json!({"@type":"getMe"}), cancel)
            .await?;
        if integer(&me["id"])? != self.owner.get() {
            return Err(TelegramError::AuthRequired);
        }
        if let Some(saved) = self.options.saved {
            if saved.owner_id == self.owner {
                self.check(saved.chat_id, Some(saved), None, false, cancel)
                    .await?;
                if !self.report.candidates.is_empty() && !self.options.deep && !self.bounded {
                    return Ok(());
                }
            } else {
                self.diagnostic(Some(saved.chat_id), TelegramError::AuthRequired);
            }
        }
        let mut all_ids = BTreeSet::new();
        // Search both the legacy owner-specific title and the title used by
        // current clients. Neither title is a substitute for marker validation.
        for query in [format!("kiyora.{}", self.owner), BRAND_QUERY.into()] {
            self.state.phase = DiscoveryPhase::Search;
            self.state.query = Some(query);
            self.state.current_chat = None;
            self.publish();
            let mut ids = BTreeSet::new();
            // Both calls are needed: local results do not establish server coverage.
            for method in ["searchChats", "searchChatsOnServer"] {
                let value = self.transport.client().read(json!({"@type":method,
                    "query":self.state.query,"type_filter":{"@type":"searchChatTypeFilterChannel"},"limit":SEARCH_LIMIT}), cancel).await?;
                let page = chat_ids(&value)?;
                if page.len() >= SEARCH_LIMIT && !self.options.deep && !self.bounded {
                    self.diagnostic(None, TelegramError::IncompleteHistory);
                }
                ids.extend(page.into_iter().take(SEARCH_LIMIT));
            }
            for chat in ids.into_iter().take(MAX_CANDIDATES) {
                if all_ids.insert(chat) {
                    self.state.stats.candidates_found = all_ids.len();
                    self.publish();
                    self.check(chat, None, None, true, cancel).await?;
                }
            }
        }
        if self.options.deep || self.bounded {
            self.search_markers(cancel).await?;
            self.deep(cancel).await?;
        }
        Ok(())
    }
    // Global message search supplies title-independent hints, including archive.
    // Never trust the returned message as a marker until the channel is verified.
    async fn search_markers(&mut self, cancel: &CancellationToken) -> Result<(), TelegramError> {
        self.state.phase = DiscoveryPhase::Search;
        self.state.query = Some("VAULT_INIT".into());
        self.state.current_chat = None;
        self.publish();
        let mut offset = String::new();
        let mut offsets = BTreeSet::new();
        let mut seen_hints = BTreeSet::new();
        let mut ambiguous = BTreeSet::new();
        for _ in 0..if self.bounded { 4 } else { 100 } {
            let result = self
                .transport
                .client()
                .read(
                    json!({"@type":"searchMessages","chat_list":null,"query":"VAULT_INIT",
                    "offset":offset,"limit":100,"filter":null,
                    "chat_type_filter":{"@type":"searchMessagesChatTypeFilterChannel"},
                    "min_date":0,"max_date":0}),
                    cancel,
                )
                .await?;
            let messages = result["messages"]
                .as_array()
                .ok_or(TelegramError::InvalidResponse)?;
            for message in messages {
                let chat = ChatId::new(integer(&message["chat_id"])?)
                    .map_err(|_| TelegramError::InvalidResponse)?;
                // Only actual protocol markers belonging to this account
                // qualify as global hints. Ordinary keyword hits are not vaults.
                let remote = match parse_message(message, chat) {
                    Ok(remote) => remote,
                    Err(error) => {
                        self.diagnostic(Some(chat), error);
                        continue;
                    }
                };
                let Ok(Some(Record::Init(init))) = remote.record() else {
                    continue;
                };
                if init.owner_telegram_user_id != self.owner
                    || remote.content != MessageContent::Text
                {
                    continue;
                }
                if !seen_hints.insert((chat, remote.id)) || ambiguous.contains(&chat) {
                    continue;
                }
                // If the global index exposes a second actual INIT in an
                // already accepted channel, verify it before rejecting the
                // ambiguity. Repeated hits for the same message are harmless.
                if let Some(candidate) = self
                    .report
                    .candidates
                    .iter()
                    .find(|c| c.channel.chat_id == chat)
                    .cloned()
                {
                    if candidate.init_message_id != remote.id {
                        match self.transport.message(chat, remote.id, cancel).await {
                            Ok(Some(actual)) => match marker(&candidate.channel, actual, None) {
                                Ok(Some(_)) => {
                                    self.report.candidates.retain(|c| c.channel.chat_id != chat);
                                    self.state.stats.vaults_found = self.report.candidates.len();
                                    ambiguous.insert(chat);
                                    self.diagnostic(Some(chat), TelegramError::InvalidVault);
                                    self.publish();
                                }
                                Ok(None) => {}
                                Err(error) => self.diagnostic(Some(chat), error),
                            },
                            Ok(None) => {}
                            Err(
                                error @ (TelegramError::Timeout
                                | TelegramError::InvalidResponse
                                | TelegramError::Request {
                                    code: 400 | 403 | 404,
                                }),
                            ) => {
                                self.diagnostic(Some(chat), error);
                            }
                            Err(error) => return Err(error),
                        }
                    }
                    continue;
                }
                // A fast history scan may have hit its cap before the marker.
                // The precise global message ID can recover that candidate.
                if !self
                    .report
                    .candidates
                    .iter()
                    .any(|c| c.channel.chat_id == chat)
                    && self.report.diagnostics.iter().any(|d| {
                        d.chat_id == Some(chat) && d.error == TelegramError::IncompleteHistory
                    })
                {
                    self.visited.remove(&chat);
                }
                if !self.visited.contains(&chat) {
                    self.state.stats.candidates_found += 1;
                    self.check(chat, None, Some(remote.id), false, cancel)
                        .await?;
                }
            }
            let next = result["next_offset"]
                .as_str()
                .ok_or(TelegramError::InvalidResponse)?;
            if next.is_empty() {
                return Ok(());
            }
            if !offsets.insert(next.to_owned()) {
                break;
            }
            offset = next.to_owned();
        }
        self.diagnostic(None, TelegramError::IncompleteHistory);
        Ok(())
    }
    async fn deep(&mut self, cancel: &CancellationToken) -> Result<(), TelegramError> {
        // loadChats advances the list, even on short pages; only 404 is EOF.
        // Reconcile the explicit list snapshot afterward to include IDs whose
        // updates arrived before this scan. Inspect archive before main.
        let mut enumerated = BTreeSet::new();
        let mut deferred = BTreeSet::new();
        let mut observed: BTreeSet<_> = self
            .transport
            .client()
            .known_chat_ids(MAX_DEEP_CHATS + 1)?
            .into_iter()
            .collect();
        for kind in ["chatListArchive", "chatListMain"] {
            // Reserve half the bounded candidate capacity for main until it
            // has been checked. The remainder can then be used by either list.
            let candidate_limit = if !self.bounded {
                MAX_DEEP_CHATS
            } else if kind == "chatListArchive" {
                BOUNDED_CHAT_LIMIT / 2
            } else {
                BOUNDED_CHAT_LIMIT
            };
            let mut exhausted = false;
            for _ in 0..if self.bounded {
                BOUNDED_LOAD_PAGES
            } else {
                MAX_LOAD_PAGES
            } {
                self.state.phase = DiscoveryPhase::Deep;
                self.publish();
                match self
                    .transport
                    .client()
                    .request(
                        json!({"@type":"loadChats","chat_list":{"@type":kind},"limit":100}),
                        Duration::from_secs(30),
                        cancel,
                    )
                    .await
                {
                    Ok(_) => {
                        // Validate newly observed channels immediately so a
                        // later page failure cannot erase verified candidates.
                        let new_ids = self
                            .transport
                            .client()
                            .known_chat_ids(MAX_DEEP_CHATS + 1)?
                            .into_iter()
                            .filter(|id| observed.insert(*id))
                            .collect();
                        deferred.extend(
                            self.deep_page(new_ids, &mut enumerated, candidate_limit, cancel)
                                .await?,
                        );
                    }
                    Err(TelegramError::Request { code: 404 }) => {
                        exhausted = true;
                        break;
                    }
                    Err(error) => return Err(error),
                }
            }
            if !exhausted {
                if !self.bounded {
                    return Err(TelegramError::IncompleteHistory);
                }
                self.diagnostic(None, TelegramError::IncompleteHistory);
            }
            let limit = if exhausted {
                MAX_DEEP_CHATS
            } else {
                BOUNDED_LOAD_PAGES * 100
            };
            let snapshot = self
                .transport
                .client()
                .read(
                    json!({"@type":"getChats","chat_list":{"@type":kind},"limit":limit}),
                    cancel,
                )
                .await?;
            let ids = chat_ids(&snapshot)?;
            if ids.len() >= limit
                || snapshot["total_count"]
                    .as_i64()
                    .is_some_and(|count| count > ids.len() as i64)
            {
                self.diagnostic(None, TelegramError::IncompleteHistory);
            }
            let ids = self.transport.client().filter_channel_ids(ids)?;
            deferred.extend(
                self.deep_page(ids, &mut enumerated, candidate_limit, cancel)
                    .await?,
            );
        }
        // Reuse any remaining budget for deferred IDs and chats known to
        // TDLib but not in either current list.
        deferred.extend(self.transport.client().known_chat_ids(MAX_DEEP_CHATS + 1)?);
        let limit = if self.bounded {
            BOUNDED_CHAT_LIMIT
        } else {
            MAX_DEEP_CHATS
        };
        let remainder = self
            .deep_page(
                deferred.into_iter().collect(),
                &mut enumerated,
                limit,
                cancel,
            )
            .await?;
        if !remainder.is_empty() {
            self.diagnostic(None, TelegramError::IncompleteHistory);
        }
        Ok(())
    }
    async fn deep_page(
        &mut self,
        page: Vec<ChatId>,
        seen: &mut BTreeSet<ChatId>,
        limit: usize,
        cancel: &CancellationToken,
    ) -> Result<Vec<ChatId>, TelegramError> {
        let mut deferred = Vec::new();
        for chat in page {
            if seen.contains(&chat) {
                continue;
            }
            if seen.len() >= limit {
                if !self.bounded {
                    return Err(TelegramError::IncompleteHistory);
                }
                deferred.push(chat);
                continue;
            }
            seen.insert(chat);
            self.state.stats.chats_enumerated = seen.len();
            self.check(chat, None, None, false, cancel).await?;
        }
        self.publish();
        Ok(deferred)
    }
}

fn chat_ids(value: &serde_json::Value) -> Result<Vec<ChatId>, TelegramError> {
    value["chat_ids"]
        .as_array()
        .ok_or(TelegramError::InvalidResponse)?
        .iter()
        .map(|id| ChatId::new(integer(id)?).map_err(|_| TelegramError::InvalidResponse))
        .collect()
}

impl TdTransport {
    pub async fn discover(
        &self,
        owner: UserId,
        cancel: &CancellationToken,
    ) -> Result<Vec<VaultCandidate>, TelegramError> {
        let report = self
            .discover_with_options(owner, DiscoveryOptions::default(), None, cancel)
            .await?;
        if let Some(error) = report.failure {
            return Err(error);
        }
        if !report.complete {
            return Err(TelegramError::IncompleteHistory);
        }
        Ok(report.candidates)
    }

    pub async fn discover_with_options(
        &self,
        owner: UserId,
        options: DiscoveryOptions,
        progress: Option<&watch::Sender<DiscoveryProgress>>,
        cancel: &CancellationToken,
    ) -> Result<DiscoveryReport, TelegramError> {
        self.discover_scoped(owner, options, false, progress, cancel)
            .await
    }

    pub async fn discover_scoped(
        &self,
        owner: UserId,
        options: DiscoveryOptions,
        bounded: bool,
        progress: Option<&watch::Sender<DiscoveryProgress>>,
        cancel: &CancellationToken,
    ) -> Result<DiscoveryReport, TelegramError> {
        let _guard = self
            .discovery_gate
            .try_lock()
            .map_err(|_| TelegramError::AlreadyRunning)?;
        let mut transport = self.clone();
        transport.client = self.client.without_read_retries();
        let mut run = DiscoveryRun {
            transport: &transport,
            owner,
            options,
            bounded,
            progress,
            state: DiscoveryProgress::default(),
            visited: BTreeSet::new(),
            report: DiscoveryReport {
                candidates: Vec::new(),
                stats: DiscoveryStats::default(),
                complete: true,
                diagnostics: Vec::new(),
                failure: None,
            },
        };
        let deadline = if bounded {
            Duration::from_secs(60)
        } else if options.deep {
            DEEP_DEADLINE
        } else {
            FAST_DEADLINE
        };
        let mut connection = self.client().connection_changes();
        let mut auth = self.client().authorization_changes();
        // A cached getChat/getMessage response alone cannot establish access
        // while offline. Wait for initial connectivity, then stop on its loss.
        let connected = tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(TelegramError::Cancelled),
            result = tokio::time::timeout(Duration::from_secs(30), async {
                if auth.borrow()["@type"] != "authorizationStateReady" {
                    return Err(TelegramError::AuthRequired);
                }
                while connection.borrow()["@type"] != "connectionStateReady" {
                    tokio::select! {
                        result = connection.changed() => result.map_err(|_| TelegramError::Closed)?,
                        result = auth.changed() => {
                            result.map_err(|_| TelegramError::Closed)?;
                            if auth.borrow()["@type"] != "authorizationStateReady" {
                                return Err(TelegramError::AuthRequired);
                            }
                        }
                    }
                }
                Ok(())
            }) => result.unwrap_or(Err(TelegramError::Network)),
        };
        let disconnected = async {
            loop {
                if connection.changed().await.is_err() {
                    return TelegramError::Closed;
                }
                if matches!(
                    connection.borrow()["@type"].as_str(),
                    Some(
                        "connectionStateWaitingForNetwork"
                            | "connectionStateConnecting"
                            | "connectionStateConnectingToProxy"
                    )
                ) {
                    return TelegramError::Network;
                }
            }
        };
        let revoked = async {
            loop {
                if auth.borrow()["@type"] != "authorizationStateReady" {
                    return TelegramError::AuthRequired;
                }
                if auth.changed().await.is_err() {
                    return TelegramError::Closed;
                }
            }
        };
        // Keep the monitors alive only after connectivity was established.
        let result = tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(TelegramError::Cancelled),
            error = disconnected, if connected.is_ok() => Err(error),
            error = revoked, if connected.is_ok() => Err(error),
            result = tokio::time::timeout(deadline, async { connected?; run.run(cancel).await }) => result.unwrap_or(Err(TelegramError::Timeout)),
        };
        if let Err(error) = result {
            run.report.complete = false;
            run.report.failure = Some(error);
        }
        run.state.phase = DiscoveryPhase::Finished;
        run.publish();
        run.report.stats = run.state.stats;
        run.report.stats.tdlib_requests = transport.client().request_count();
        Ok(run.report)
    }
    /// Only called for an explicit create intent. The caller journals the returned
    /// chat before publishing INIT and resumes that chat after interruption.
    pub async fn create_channel(
        &self,
        owner: UserId,
        cancel: &CancellationToken,
    ) -> Result<ChannelInfo, TelegramError> {
        self.create_channel_named(owner, None, cancel).await
    }
    pub async fn create_channel_named(
        &self,
        owner: UserId,
        title: Option<String>,
        cancel: &CancellationToken,
    ) -> Result<ChannelInfo, TelegramError> {
        // A human-facing name is not the protocol identity of a Vault.
        // Existing legacy `kiyora.<owner>` channels remain discoverable by
        // owner identity and validated initialization metadata.
        let title = title.unwrap_or_else(|| DEFAULT_VAULT_TITLE.to_owned());
        if title.trim().is_empty() || title.chars().count() > 128 || title.contains('\0') {
            return Err(TelegramError::InvalidInput);
        }
        let result=self.client().request(json!({"@type":"createNewSupergroupChat","title":title,"is_forum":false,"is_channel":true,"description":"kiyora personal music vault","location":null,"message_auto_delete_time":0,"for_import":false}),std::time::Duration::from_secs(60),cancel).await?;
        let chat =
            ChatId::new(integer(&result["id"])?).map_err(|_| TelegramError::InvalidResponse)?;
        self.verify_channel(chat, owner, cancel).await
    }
}

#[cfg(test)]
mod tests;
