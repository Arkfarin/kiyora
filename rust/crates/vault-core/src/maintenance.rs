//! Automatic snapshots share the existing service's single writer. Destructive
//! GC retains its separate persisted plan and explicit confirmation boundary.
use crate::{ApiError, ErrorCode};
use serde::{Deserialize, Serialize};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use vault_sync::{RuntimeMode, SyncEngine};
use vault_telegram::Telegram;

const KEY: &str = "maintenance.config.v1";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(deny_unknown_fields)]
pub struct MaintenanceConfig {
    pub enabled: bool,
    pub max_events: u64,
    pub max_log_bytes: u64,
    pub max_age_seconds: u64,
    pub idle_seconds: u64,
    // Delay before retrying a failed check or snapshot. A healthy unchanged
    // vault sleeps until new work arrives or the snapshot age threshold.
    pub check_interval_seconds: u64,
}
impl Default for MaintenanceConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            max_events: 10_000,
            max_log_bytes: 16 * 1024 * 1024,
            max_age_seconds: 86_400,
            idle_seconds: 15,
            check_interval_seconds: 30,
        }
    }
}
impl MaintenanceConfig {
    pub fn validate(&self) -> Result<(), ApiError> {
        if self.max_events == 0
            || self.max_log_bytes == 0
            || self.max_age_seconds == 0
            || self.max_age_seconds > 365 * 86_400
            || self.idle_seconds > 86_400
            || !(1..=3600).contains(&self.check_interval_seconds)
        {
            return Err(ApiError::new(ErrorCode::InvalidInput));
        }
        Ok(())
    }
    fn threshold_reached(&self, events: u64, bytes: Option<u64>, age: Option<u64>) -> bool {
        self.enabled
            && events > 0
            && (events >= self.max_events
                || bytes.is_some_and(|bytes| bytes >= self.max_log_bytes)
                || age.is_some_and(|age| age >= self.max_age_seconds))
    }

    /// Age is the only maintenance threshold that advances without a new
    /// event. Wake exactly when it can become due; event/byte thresholds are
    /// re-evaluated when the service observes new work or a successful sync.
    fn next_age_check(
        &self,
        events: u64,
        created_at_unix: Option<u64>,
        now_unix: Option<u64>,
    ) -> Option<Duration> {
        if !self.enabled || events == 0 {
            return None;
        }
        let due_at = created_at_unix?.checked_add(self.max_age_seconds)?;
        Some(Duration::from_secs(due_at.saturating_sub(now_unix?)))
    }
}

/// A clean, unchanged vault has no recurring maintenance timer. Incomplete
/// diagnostic data is not treated as evidence of a threshold being reached.
pub(crate) struct Assessment {
    pub due: bool,
    pub next_check: Option<Duration>,
}

pub(crate) async fn load<T: Telegram>(
    engine: &SyncEngine<T>,
) -> Result<MaintenanceConfig, ApiError> {
    let config = match engine.local_setting(KEY.into()).await? {
        Some(raw) => serde_json::from_str(&raw).map_err(|_| ApiError::new(ErrorCode::Integrity))?,
        None => MaintenanceConfig::default(),
    };
    config.validate()?;
    Ok(config)
}
pub(crate) async fn save<T: Telegram>(
    engine: &SyncEngine<T>,
    config: &MaintenanceConfig,
) -> Result<(), ApiError> {
    config.validate()?;
    engine
        .set_local_setting(
            KEY.into(),
            serde_json::to_string(config).map_err(|_| ApiError::new(ErrorCode::Internal))?,
        )
        .await?;
    Ok(())
}

pub(crate) async fn assess<T: Telegram>(
    engine: &mut SyncEngine<T>,
    config: &MaintenanceConfig,
) -> Result<Assessment, ApiError> {
    let idle = Assessment {
        due: false,
        next_check: None,
    };
    if !config.enabled || engine.status().await?.mode != RuntimeMode::OnlineReady {
        return Ok(idle);
    }
    if engine
        .reader()
        .shared_settings()
        .await?
        .gc_device_id
        .as_deref()
        != Some(engine.device_id())
    {
        return Ok(idle);
    }
    let metrics = engine.reader().diagnostics().await?;
    if metrics.pending_commands > 0 || engine.reader().has_pending_gc().await? {
        return Ok(idle);
    }
    let observation = engine
        .local_setting("snapshot.diagnostics.v1".into())
        .await?
        .map(|raw| {
            serde_json::from_str::<serde_json::Value>(&raw)
                .map_err(|_| ApiError::new(ErrorCode::Integrity))
        })
        .transpose()?;
    let bytes = observation
        .as_ref()
        .and_then(|v| v["uncovered_log_bytes"].as_u64());
    let created_at = observation
        .as_ref()
        .and_then(|v| v["created_at_unix"].as_u64());
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|elapsed| elapsed.as_secs());
    let age = now.and_then(|now| now.checked_sub(created_at?));
    let repair_copies = engine
        .verified_snapshot()
        .is_some_and(|snapshot| !snapshot.primary_healthy);
    let due = repair_copies || config.threshold_reached(metrics.uncovered_events, bytes, age);
    Ok(Assessment {
        due,
        next_check: if due {
            None
        } else {
            config.next_age_check(metrics.uncovered_events, created_at, now)
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn maintenance_thresholds_do_not_create_empty_snapshots_or_guess_unknown_age() {
        let config = MaintenanceConfig::default();
        assert!(!config.threshold_reached(0, Some(u64::MAX), Some(u64::MAX)));
        assert!(!config.threshold_reached(1, None, None));
        assert!(config.threshold_reached(config.max_events, None, None));
        assert!(config.threshold_reached(1, Some(config.max_log_bytes), None));
        assert!(config.threshold_reached(1, None, Some(config.max_age_seconds)));
        assert!(
            !MaintenanceConfig {
                enabled: false,
                ..config.clone()
            }
            .threshold_reached(u64::MAX, None, None)
        );
        assert!(
            MaintenanceConfig {
                check_interval_seconds: 0,
                ..config
            }
            .validate()
            .is_err()
        );
    }
    #[test]
    fn maintenance_age_timer_exists_only_when_uncovered_events_can_age() {
        let config = MaintenanceConfig {
            max_age_seconds: 100,
            ..Default::default()
        };
        assert_eq!(config.next_age_check(0, Some(100), Some(150)), None);
        assert_eq!(config.next_age_check(1, None, Some(150)), None);
        assert_eq!(config.next_age_check(1, Some(100), None), None);
        assert_eq!(
            config.next_age_check(1, Some(100), Some(150)),
            Some(Duration::from_secs(50))
        );
        // Snapshot timestamps can be ahead of the local clock. Do not poll
        // until that age threshold actually becomes reachable.
        assert_eq!(
            config.next_age_check(1, Some(200), Some(150)),
            Some(Duration::from_secs(150))
        );
        assert_eq!(
            config.next_age_check(1, Some(100), Some(200)),
            Some(Duration::ZERO)
        );
        assert_eq!(config.next_age_check(1, Some(u64::MAX), Some(200)), None);
        assert_eq!(
            MaintenanceConfig {
                enabled: false,
                ..config
            }
            .next_age_check(1, Some(100), Some(150)),
            None
        );
    }
    #[tokio::test]
    #[allow(clippy::unwrap_used)]
    async fn automatic_maintenance_respects_coordinator_gc_and_connection_gates() {
        use tokio_util::sync::CancellationToken;
        use uuid::Uuid;
        use vault_domain::{ChatId, UserId};
        use vault_protocol::{Record, VaultInit, encode_text};
        use vault_testkit::{FakeServer, Faults};
        let binding = vault_db::Binding {
            vault_id: Uuid::new_v4(),
            chat_id: ChatId::new(-100).unwrap(),
            owner_id: UserId::new(42).unwrap(),
        };
        let server = FakeServer::new(binding.chat_id, binding.owner_id);
        let transport = server.client().unwrap();
        let cancel = CancellationToken::new();
        transport
            .send_text(
                binding.chat_id,
                encode_text(&Record::Init(VaultInit {
                    vault_id: binding.vault_id,
                    owner_telegram_user_id: binding.owner_id,
                    created_by: "test".into(),
                    created_at_utc: "2026-10-24T00:00:00Z".into(),
                }))
                .unwrap(),
                &cancel,
            )
            .await
            .unwrap();
        let mut engine = SyncEngine::new(
            transport,
            vault_db::Database::memory(binding).unwrap(),
            "owner".into(),
        );
        engine.initialize(&cancel).await.unwrap();
        let config = MaintenanceConfig {
            max_events: 1,
            ..Default::default()
        };
        save(&engine, &config).await.unwrap();
        assert_eq!(load(&engine).await.unwrap(), config);
        assert!(!assess(&mut engine, &config).await.unwrap().due);
        engine
            .assign_gc_coordinator(Uuid::new_v4(), Some("owner".into()), None, false, &cancel)
            .await
            .unwrap();
        assert!(assess(&mut engine, &config).await.unwrap().due);
        // An audited nonempty tail with relaxed size/count limits is driven
        // by its age deadline, without repetitive checks while it is young.
        let key = "snapshot.diagnostics.v1".to_owned();
        let original_observed = engine.local_setting(key.clone()).await.unwrap().unwrap();
        let mut observed: serde_json::Value = serde_json::from_str(&original_observed).unwrap();
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs();
        observed["created_at_unix"] = (now - 10).into();
        engine
            .set_local_setting(key.clone(), observed.to_string())
            .await
            .unwrap();
        let age_config = MaintenanceConfig {
            max_events: u64::MAX,
            max_log_bytes: u64::MAX,
            max_age_seconds: 120,
            ..config.clone()
        };
        let check = assess(&mut engine, &age_config).await.unwrap();
        assert!(!check.due);
        assert!(
            matches!(check.next_check, Some(delay) if delay >= Duration::from_secs(109) && delay <= Duration::from_secs(110))
        );
        observed["created_at_unix"] = (now - 120).into();
        engine
            .set_local_setting(key.clone(), observed.to_string())
            .await
            .unwrap();
        let check = assess(&mut engine, &age_config).await.unwrap();
        assert!(check.due);
        assert!(check.next_check.is_none());
        engine
            .set_local_setting(key, original_observed)
            .await
            .unwrap();
        let gc = engine.plan_gc(&cancel).await.unwrap();
        assert!(
            !assess(&mut engine, &config).await.unwrap().due,
            "a pending GC plan owns maintenance"
        );
        engine.abandon_gc(gc.plan.plan_id).await.unwrap();
        assert!(assess(&mut engine, &config).await.unwrap().due);
        server
            .set_faults(Faults {
                offline: true,
                ..Default::default()
            })
            .unwrap();
        assert!(engine.catch_up(&cancel).await.is_err());
        let calls = server.history_calls().unwrap();
        assert!(!assess(&mut engine, &config).await.unwrap().due);
        assert_eq!(
            server.history_calls().unwrap(),
            calls,
            "offline maintenance must not attempt remote work"
        );
    }
}
