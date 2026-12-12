//! Vault operations retain backend ownership checks, journals and online guards.
use super::{BridgeError, Session, auth::Operation, id, invalid, runtime};
use vault_core::{ApiError, ErrorCode, VaultRequest, VaultResponse};

#[derive(Debug, Clone)]
pub enum Mode {
    AuthRequired,
    Discovering,
    Syncing,
    OnlineReady,
    Reconnecting,
    DegradedReadonly,
}
#[derive(Debug, Clone)]
pub struct Status {
    pub session: Session,
    pub mode: Mode,
    pub cursor: Option<String>,
    pub generation: Option<u64>,
}
impl From<vault_core::Status> for Status {
    fn from(s: vault_core::Status) -> Self {
        use vault_sync::RuntimeMode as M;
        Self {
            session: s.context.into(),
            mode: match s.mode {
                M::AuthRequired => Mode::AuthRequired,
                M::Discovering => Mode::Discovering,
                M::Syncing => Mode::Syncing,
                M::OnlineReady => Mode::OnlineReady,
                M::Reconnecting => Mode::Reconnecting,
                M::DegradedReadonly => Mode::DegradedReadonly,
            },
            cursor: s.vault.as_ref().map(|v| v.cursor.clone()),
            generation: s.vault.map(|v| v.generation),
        }
    }
}
#[derive(Debug, Clone)]
pub struct Creation {
    pub vault_id: String,
    pub chat_id: Option<String>,
    pub stage: String,
}
#[derive(Debug, Clone)]
pub struct SessionDetails {
    pub session: Session,
    pub event_sequence: String,
    pub chat_id: Option<String>,
    pub api_configured: bool,
    pub connection: String,
    pub service_running: bool,
    pub repair_required: bool,
    pub playback_volume: f64,
    pub creation: Option<Creation>,
}
pub async fn session_details(session_id: String) -> Result<SessionDetails, BridgeError> {
    let s = runtime()
        .await?
        .backend
        .session_info(id(&session_id)?)
        .await?;
    Ok(SessionDetails {
        session: s.context.into(),
        event_sequence: s.event_sequence,
        chat_id: s.chat_id.map(|v| v.to_string()),
        api_configured: s.api_configured,
        connection: s.telegram_connection,
        service_running: s.service_running,
        repair_required: s.repair_required,
        playback_volume: f64::from(s.playback_volume),
        creation: s.creation.map(|c| Creation {
            vault_id: c.vault_id.to_string(),
            chat_id: c.chat_id.map(|v| v.to_string()),
            stage: c.stage,
        }),
    })
}
pub async fn status() -> Result<Status, BridgeError> {
    Ok(runtime().await?.backend.runtime_status().await?.into())
}
#[derive(Debug, Clone)]
pub struct Candidate {
    pub vault_id: String,
    pub chat_id: String,
    pub title: String,
}
pub async fn discover(
    session_id: String,
    operation: &Operation,
) -> Result<Vec<Candidate>, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .discover_vaults(id(&session_id)?, &operation.token)
        .await?
        .into_iter()
        .map(|c| Candidate {
            vault_id: c.init.vault_id.to_string(),
            chat_id: c.channel.chat_id.to_string(),
            title: c.channel.title,
        })
        .collect())
}
#[derive(Debug, Clone)]
pub struct DiscoveryResult {
    pub candidates: Vec<Candidate>,
    pub complete: bool,
}
fn discovery_result(
    report: vault_telegram::DiscoveryReport,
) -> Result<DiscoveryResult, BridgeError> {
    // A verified candidate does not make a failed scan successful: callers
    // must distinguish a transport failure from a completed search. Bounded
    // enumeration is explicitly reported as incomplete below and is not an
    // indication that the account is empty.
    if let Some(error) = report.failure
        && !matches!(error, vault_telegram::TelegramError::IncompleteHistory)
    {
        return Err(vault_core::ApiError::from(error).into());
    }
    Ok(DiscoveryResult {
        complete: report.complete,
        candidates: report
            .candidates
            .into_iter()
            .map(|c| Candidate {
                vault_id: c.init.vault_id.to_string(),
                chat_id: c.channel.chat_id.to_string(),
                title: c.channel.title,
            })
            .collect(),
    })
}
pub async fn discover_all(
    session_id: String,
    extended: bool,
    operation: &Operation,
) -> Result<DiscoveryResult, BridgeError> {
    let report = runtime()
        .await?
        .backend
        .discover_vaults_scoped(
            id(&session_id)?,
            extended,
            !extended,
            None,
            &operation.token,
        )
        .await?;
    discovery_result(report)
}

pub async fn attach(
    session_id: String,
    chat_id: String,
    operation: &Operation,
) -> Result<Status, BridgeError> {
    let chat = chat_id.parse().map_err(|_| invalid())?;
    Ok(runtime()
        .await?
        .backend
        .attach_vault(id(&session_id)?, chat, &operation.token)
        .await?
        .into())
}
pub async fn create(
    session_id: String,
    title: Option<String>,
    operation: &Operation,
) -> Result<Status, BridgeError> {
    Ok(runtime()
        .await?
        .backend
        .create_vault_named(id(&session_id)?, title, &operation.token)
        .await?
        .into())
}
pub async fn resume_creation(
    session_id: String,
    chat_id: String,
    operation: &Operation,
) -> Result<Status, BridgeError> {
    let chat = chat_id.parse().map_err(|_| invalid())?;
    Ok(runtime()
        .await?
        .backend
        .resume_vault_creation(id(&session_id)?, chat, &operation.token)
        .await?
        .into())
}
pub async fn synchronize(session_id: String, operation: &Operation) -> Result<(), BridgeError> {
    match runtime()
        .await?
        .backend
        .service_request(id(&session_id)?, VaultRequest::Sync, &operation.token)
        .await?
    {
        VaultResponse::Synced => Ok(()),
        _ => Err(ApiError::new(ErrorCode::Internal).into()),
    }
}

#[cfg(test)]
mod discovery_tests {
    use super::*;
    use vault_protocol::VaultInit;
    use vault_telegram::{
        ChannelInfo, DiscoveryReport, DiscoveryStats, TelegramError, VaultCandidate,
    };

    fn report(failure: Option<TelegramError>, complete: bool) -> DiscoveryReport {
        let vault_id = uuid::Uuid::new_v4();
        let owner = vault_domain::UserId::new(42).unwrap();
        DiscoveryReport {
            candidates: vec![VaultCandidate {
                protocol: 1,
                channel: ChannelInfo {
                    chat_id: vault_domain::ChatId::new(-100).unwrap(),
                    owner_id: owner,
                    title: "Renamed Vault".into(),
                },
                init: VaultInit {
                    vault_id,
                    owner_telegram_user_id: owner,
                    created_by: "kiyora".into(),
                    created_at_utc: "2026-12-12T00:00:00Z".into(),
                },
                init_message_id: vault_domain::MessageId::new(10).unwrap(),
            }],
            complete,
            stats: DiscoveryStats::default(),
            diagnostics: Vec::new(),
            failure,
        }
    }

    #[test]
    fn tdlib_failure_with_a_partial_result_must_not_be_silenced() {
        assert!(discovery_result(report(Some(TelegramError::Network), false)).is_err());
    }

    #[test]
    fn incomplete_scan_preserves_verified_candidate_and_never_claims_empty() {
        let partial = discovery_result(report(Some(TelegramError::IncompleteHistory), false))
            .expect("an incomplete scan has a usable partial result");
        assert!(!partial.complete);
        assert_eq!(partial.candidates.len(), 1);
        assert_eq!(partial.candidates[0].title, "Renamed Vault");
    }
}
