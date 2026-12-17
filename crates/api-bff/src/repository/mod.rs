use crate::{
    auth::ExecutionMode,
    horizondb_repo::{HorizonDbError, HorizonDbReadinessReport, HorizonDbRepository},
};
use serde::{Deserialize, Serialize};

/// Describes the active data backend and readiness posture without ever
/// disguising a failed database connection as a healthy production deployment.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RepositoryReadiness {
    pub ready: bool,
    pub execution_mode: ExecutionMode,
    pub backend_kind: String,
    pub db_connected: bool,
    pub schemas_verified: bool,
    pub tls_mode: String,
    pub demo_fallback_active: bool,
    pub wire_status: String,
    pub error: Option<String>,
}

/// Evaluates readiness strictly according to `ExecutionMode`.
/// Production requires verified TLS and the required schemas. Demo always serves
/// in-memory data, independently of whether its optional database probe succeeds.
pub async fn evaluate_repository_readiness(
    repo: &HorizonDbRepository,
    mode: ExecutionMode,
) -> RepositoryReadiness {
    match repo.probe_readiness(mode).await {
        Ok(HorizonDbReadinessReport {
            connected,
            tls_mode,
            schemas_verified,
            wire_status_code,
            error_detail,
            ..
        }) => {
            let ready = match mode {
                ExecutionMode::Production => connected && schemas_verified,
                ExecutionMode::Demo => true,
            };
            RepositoryReadiness {
                ready,
                execution_mode: mode,
                backend_kind: if mode == ExecutionMode::Production {
                    "HorizonDbPostgreSql17".to_string()
                } else {
                    "DemoInMemoryDataset".to_string()
                },
                db_connected: connected,
                schemas_verified,
                tls_mode,
                demo_fallback_active: mode.is_demo(),
                wire_status: wire_status_code,
                error: error_detail,
            }
        }
        Err(err) => match mode {
            ExecutionMode::Production => {
                tracing::warn!(%err, "Production database is not ready");
                RepositoryReadiness {
                    ready: false,
                    execution_mode: ExecutionMode::Production,
                    backend_kind: "HorizonDbPostgreSql17".to_string(),
                    db_connected: false,
                    schemas_verified: false,
                    tls_mode: repo.ssl_mode().to_string(),
                    demo_fallback_active: false,
                    wire_status: "UNHEALTHY_DB_ERROR".to_string(),
                    error: Some("DATABASE_UNAVAILABLE".to_string()),
                }
            }
            ExecutionMode::Demo => {
                let wire_status = match &err {
                    HorizonDbError::NotConfigured => {
                        "DEMO_IN_MEMORY_MODE (HORIZONDB_URL not set; serving isolated demo dataset)"
                            .to_string()
                    }
                    other => format!(
                        "DEMO_IN_MEMORY_MODE (HorizonDB unreachable: {}; serving isolated demo dataset)",
                        other
                    ),
                };
                RepositoryReadiness {
                    ready: true,
                    execution_mode: ExecutionMode::Demo,
                    backend_kind: "DemoInMemoryDataset".to_string(),
                    db_connected: false,
                    schemas_verified: false,
                    tls_mode: repo.ssl_mode().to_string(),
                    demo_fallback_active: true,
                    wire_status,
                    error: Some(err.to_string()),
                }
            }
        },
    }
}
