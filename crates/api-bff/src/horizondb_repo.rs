use crate::auth::ExecutionMode;
use native_tls::{Certificate, Protocol, TlsConnector};
use postgres_native_tls::MakeTlsConnector;
use serde::{Deserialize, Serialize};
use std::fmt;
use std::future::Future;
use std::path::PathBuf;
use std::time::Duration;
use tokio_postgres::{config::SslMode, Client, Config};

pub const REQUIRED_HORIZON_SCHEMAS: [&str; 5] = [
    "contract_finance",
    "industry_master",
    "matching_core",
    "pii_vault",
    "saas_control",
];
const READINESS_TIMEOUT: Duration = Duration::from_secs(5);
const RUNTIME_DB_TIMEOUT: Duration = Duration::from_secs(10);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum HorizonDbError {
    NotConfigured,
    TlsRequiredInProduction { current_ssl_mode: String },
    ConnectionFailed(String),
    QueryFailed(String),
    ReadinessTimeout,
    RuntimeOperationTimeout,
    UnsafeDatabaseRole,
    MigrationIoError { path: String, detail: String },
    MigrationSqlError { step: String, detail: String },
    MissingRequiredSchemas(Vec<String>),
}

impl fmt::Display for HorizonDbError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotConfigured => {
                write!(f, "A PostgreSQL connection configuration is required")
            }
            Self::TlsRequiredInProduction { current_ssl_mode } => write!(
                f,
                "Production mode requires TLS (sslmode=require or verify-full), got '{}'",
                current_ssl_mode
            ),
            Self::ConnectionFailed(msg) => write!(f, "HorizonDB wire connection failed: {}", msg),
            Self::QueryFailed(msg) => write!(f, "HorizonDB query failed: {}", msg),
            Self::ReadinessTimeout => write!(f, "PostgreSQL readiness probe timed out"),
            Self::RuntimeOperationTimeout => write!(f, "PostgreSQL runtime operation timed out"),
            Self::UnsafeDatabaseRole => {
                write!(
                    f,
                    "The production runtime role must be non-administrative and subject to RLS"
                )
            }
            Self::MigrationIoError { path, detail } => {
                write!(f, "Failed to read SQL file '{}': {}", path, detail)
            }
            Self::MigrationSqlError { step, detail } => {
                write!(f, "SQL execution failed in step '{}': {}", step, detail)
            }
            Self::MissingRequiredSchemas(missing) => write!(
                f,
                "Required HorizonDB schemas missing: {}",
                missing.join(", ")
            ),
        }
    }
}

impl std::error::Error for HorizonDbError {}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HorizonDbReadinessReport {
    pub execution_mode: String,
    pub connected: bool,
    pub tls_mode: String,
    pub schemas_verified: bool,
    pub verified_schemas: Vec<String>,
    pub wire_status_code: String,
    pub error_detail: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MigrationReport {
    pub ddl_applied: bool,
    pub seed_applied: bool,
    pub verified_schemas: Vec<String>,
}

/// Demo architecture configuration and fixtures, plus a separate PostgreSQL wire probe.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HorizonDbCoreStatus {
    pub architecture_source: String,
    pub azure_resource_verified: bool,
    pub resource_type: String,
    pub api_version: String,
    pub cluster_name: Option<String>,
    pub resource_group: Option<String>,
    pub pool_name: String,
    pub parameter_group_name: Option<String>,
    pub primary_endpoint: Option<String>,
    pub readonly_replica_endpoint: Option<String>,
    pub pg_version: String,
    pub storage_zone_gb: u32,
    pub compute_vcores: u32,
    pub wire_protocol_driver: String,
    pub wire_connection_state: String,
    pub logical_schemas: Vec<HorizonLogicalSchemaSummary>,
    pub ai_publication_gate: PublicationGateSummary,
    pub hybrid_rrf_function: String,
    pub pii_vault_rpc: String,
    pub durable_workflows: Vec<DurableWorkflowInstance>,
    pub contracts_and_finance: ContractFinanceOverview,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HorizonLogicalSchemaSummary {
    pub schema_name: String,
    pub purpose_ja: String,
    pub tables_and_views: Vec<String>,
    pub rls_force_enabled: bool,
    pub row_count_estimate: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AiStagingRecord {
    pub entity_type: String,
    pub entity_id: String,
    pub entity_code: String,
    pub model_version: String,
    pub validation_status: String,
    pub validation_errors: Vec<String>,
    pub visible_in_published_view: bool,
    pub generated_at: String,
    pub published_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PublicationGateSummary {
    pub invariant_rule: String,
    pub job_staging_views: Vec<String>,
    pub published_records_count: usize,
    pub quarantined_or_pending_count: usize,
    pub staging_records: Vec<AiStagingRecord>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DurableWorkflowInstance {
    pub workflow_id: String,
    pub tenant_id: String,
    pub workflow_type: String,
    pub subject_id: String,
    pub subject_label: String,
    pub current_state: String,
    pub wake_at: String,
    pub retry_count: i32,
    pub state_payload: serde_json::Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DispatchContractRecord {
    pub dispatch_contract_id: String,
    pub tenant_id: String,
    pub contract_number: String,
    pub client_name: String,
    pub workplace_name: String,
    pub org_unit_name: String,
    pub job_id: String,
    pub start_date: String,
    pub end_date: String,
    pub billing_rate_hourly_yen: i32,
    pub wage_hourly_yen: i32,
    pub margin_ratio_pct: f64,
    pub max_overtime_hours_month: f64,
    pub safety_hygiene_terms: String,
    pub contract_status: String,
    pub employment_contract_number: String,
    pub conflict_date_notice_confirmed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ArReceivableRecord {
    pub ar_id: String,
    pub tenant_id: String,
    pub dispatch_contract_id: String,
    pub client_name: String,
    pub billing_month: String,
    pub billable_minutes: i32,
    pub subtotal_yen: i64,
    pub consumption_tax_yen: i64,
    pub total_invoiced_yen: i64,
    pub due_date: String,
    pub invoice_status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApPayrollRecord {
    pub ap_id: String,
    pub tenant_id: String,
    pub staff_id: String,
    pub staff_masked_name: String,
    pub pay_period: String,
    pub worked_minutes: i32,
    pub gross_pay_yen: i64,
    pub social_insurance_deduction_yen: i64,
    pub withholding_tax_yen: i64,
    pub net_pay_yen: i64,
    pub payment_date: String,
    pub payroll_status: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ContractFinanceOverview {
    pub tenant_id: String,
    pub lean4_margin_invariant_verified: bool,
    pub dispatch_contracts: Vec<DispatchContractRecord>,
    pub ar_receivables: Vec<ArReceivableRecord>,
    pub ap_payrolls: Vec<ApPayrollRecord>,
    pub total_ar_invoiced_yen: i64,
    pub total_ap_gross_yen: i64,
    pub gross_profit_yen: i64,
}

/// Live `tokio-postgres` repository connector for Azure HorizonDB.
#[derive(Debug, Clone)]
pub struct HorizonDbRepository {
    pub cluster_name: Option<String>,
    pub resource_group: Option<String>,
    pub pool_name: String,
    pub parameter_group_name: Option<String>,
    pub primary_endpoint: Option<String>,
    pub readonly_endpoint: Option<String>,
    pub db_user: String,
    pub db_name: String,
    pub ssl_mode: String,
    pub explicit_connection_url: Option<String>,
}

impl Default for HorizonDbRepository {
    fn default() -> Self {
        Self::from_env()
    }
}

impl HorizonDbRepository {
    pub fn from_env() -> Self {
        let configured = |key| {
            std::env::var(key)
                .ok()
                .filter(|value| !value.trim().is_empty())
        };
        let cluster_name = configured("HORIZONDB_CLUSTER_NAME");
        let resource_group = configured("AZURE_RESOURCE_GROUP");
        let primary_endpoint = configured("HORIZONDB_ENDPOINT");
        let readonly_endpoint = configured("HORIZONDB_READONLY_ENDPOINT");
        let db_user = std::env::var("HORIZONDB_USER").unwrap_or_else(|_| "hdbadmin".to_string());
        let db_name = std::env::var("HORIZONDB_DBNAME").unwrap_or_else(|_| "postgres".to_string());
        let ssl_mode = std::env::var("HORIZONDB_SSLMODE").unwrap_or_else(|_| "require".to_string());
        let explicit_connection_url = std::env::var("HORIZONDB_URL")
            .ok()
            .or_else(|| std::env::var("DATABASE_URL").ok())
            .filter(|s| !s.trim().is_empty());
        Self {
            parameter_group_name: cluster_name.as_ref().map(|name| format!("{name}-pg17")),
            cluster_name,
            resource_group,
            pool_name: "defaultpool".to_string(),
            primary_endpoint,
            readonly_endpoint,
            db_user,
            db_name,
            ssl_mode,
            explicit_connection_url,
        }
    }

    pub fn with_connection_config(connection_url: Option<String>, ssl_mode: &str) -> Self {
        let mut repo = Self::from_env();
        repo.explicit_connection_url = connection_url;
        repo.ssl_mode = ssl_mode.to_string();
        repo
    }

    pub fn ssl_mode(&self) -> &str {
        &self.ssl_mode
    }

    fn connection_config(&self, mode: ExecutionMode) -> Result<Config, HorizonDbError> {
        let ssl = match self.ssl_mode.as_str() {
            "require" | "verify-full" => SslMode::Require,
            "disable" if mode == ExecutionMode::Demo => SslMode::Disable,
            _ => {
                return Err(HorizonDbError::TlsRequiredInProduction {
                    current_ssl_mode: self.ssl_mode.clone(),
                });
            }
        };
        let mut config = if let Some(ref url) = self.explicit_connection_url {
            url.parse::<Config>().map_err(|_| {
                HorizonDbError::ConnectionFailed(
                    "Invalid PostgreSQL connection configuration".into(),
                )
            })?
        } else if mode == ExecutionMode::Demo {
            let endpoint = self
                .primary_endpoint
                .as_deref()
                .ok_or(HorizonDbError::NotConfigured)?;
            let password = std::env::var("HORIZONDB_PASSWORD")
                .ok()
                .filter(|value| !value.is_empty())
                .ok_or(HorizonDbError::NotConfigured)?;
            let mut config = Config::new();
            config
                .host(endpoint)
                .user(&self.db_user)
                .dbname(&self.db_name)
                .password(password)
                .connect_timeout(Duration::from_secs(2));
            config
        } else {
            return Err(HorizonDbError::NotConfigured);
        };
        if mode == ExecutionMode::Production && config.get_ssl_mode() == SslMode::Disable {
            return Err(HorizonDbError::TlsRequiredInProduction {
                current_ssl_mode: "disable".into(),
            });
        }
        config.ssl_mode(ssl);
        Ok(config)
    }

    async fn connect_with_driver(
        &self,
        mode: ExecutionMode,
    ) -> Result<
        (
            Client,
            impl Future<Output = Result<(), tokio_postgres::Error>> + Send + 'static,
        ),
        HorizonDbError,
    > {
        let config = self.connection_config(mode)?;
        let mut builder = TlsConnector::builder();
        builder.min_protocol_version(Some(Protocol::Tlsv12));
        if let Some(path) = std::env::var_os("HORIZONDB_CA_CERT") {
            let pem = std::fs::read(path)
                .map_err(|err| HorizonDbError::ConnectionFailed(err.to_string()))?;
            builder.add_root_certificate(
                Certificate::from_pem(&pem)
                    .map_err(|err| HorizonDbError::ConnectionFailed(err.to_string()))?,
            );
        }
        let tls = MakeTlsConnector::new(
            builder
                .build()
                .map_err(|err| HorizonDbError::ConnectionFailed(err.to_string()))?,
        );
        tokio::time::timeout(Duration::from_secs(3), config.connect(tls))
            .await
            .map_err(|_| HorizonDbError::ConnectionFailed("connection timed out".into()))?
            .map_err(|err| HorizonDbError::ConnectionFailed(err.to_string()))
    }

    async fn connect(&self, mode: ExecutionMode) -> Result<Client, HorizonDbError> {
        let (client, connection) = self.connect_with_driver(mode).await?;
        tokio::spawn(async move {
            if let Err(err) = connection.await {
                tracing::warn!(%err, "PostgreSQL connection closed with an error");
            }
        });
        Ok(client)
    }

    async fn run_connected<T, Fut>(
        &self,
        mode: ExecutionMode,
        operation: impl FnOnce(Client) -> Fut,
    ) -> Result<T, HorizonDbError>
    where
        Fut: Future<Output = Result<T, HorizonDbError>>,
    {
        let (client, connection) = self.connect_with_driver(mode).await?;
        // Keep the driver in the request future so a timeout drops the socket.
        tokio::select! {
            biased;
            result = operation(client) => result,
            result = connection => Err(HorizonDbError::ConnectionFailed(match result {
                Ok(()) => "connection closed before the operation finished".into(),
                Err(err) => err.to_string(),
            })),
        }
    }

    pub(crate) async fn with_runtime_client<T, Fut>(
        &self,
        mode: ExecutionMode,
        operation: impl FnOnce(Client) -> Fut,
    ) -> Result<T, HorizonDbError>
    where
        Fut: Future<Output = T>,
    {
        let validated = |client| async move {
            Self::validate_runtime_client(&client, mode).await?;
            Ok(operation(client).await)
        };
        tokio::time::timeout(RUNTIME_DB_TIMEOUT, self.run_connected(mode, validated))
            .await
            .map_err(|_| HorizonDbError::RuntimeOperationTimeout)?
    }

    async fn validate_runtime_client(
        client: &Client,
        mode: ExecutionMode,
    ) -> Result<(), HorizonDbError> {
        if mode == ExecutionMode::Production {
            let row = client
                .query_one(
                    "SELECT rolsuper OR rolbypassrls OR rolcreaterole OR rolcreatedb,
                        (SELECT count(*) = 6 FROM pg_class WHERE oid = ANY(ARRAY[
                            to_regclass('matching_core.job_orders'),
                            to_regclass('matching_core.staff_profiles'),
                            to_regclass('matching_core.job_order_ai_staging'),
                            to_regclass('matching_core.staff_ai_staging'),
                            to_regclass('contract_finance.client_workplaces'),
                            to_regclass('contract_finance.staff_org_unit_tenures')
                        ]) AND relrowsecurity AND relforcerowsecurity AND row_security_active(oid)),
                        EXISTS (
                            SELECT 1 FROM pg_catalog.pg_attribute
                            WHERE attrelid = to_regclass('matching_core.staff_profiles')
                              AND attname = 'day_dispatch_exception_verified'
                              AND atttypid = 'pg_catalog.bool'::regtype
                              AND attnotnull AND NOT attisdropped
                        ),
                        pg_catalog.has_schema_privilege(
                            pg_catalog.to_regnamespace('pii_vault'), 'USAGE, CREATE'
                        ) IS TRUE,
                        EXISTS (
                            SELECT 1 FROM pg_catalog.pg_class c
                            WHERE c.oid = to_regclass('contract_finance.staff_indefinite_employment_verifications')
                              AND c.relrowsecurity AND c.relforcerowsecurity AND row_security_active(c.oid)
                              AND NOT pg_has_role(c.relowner, 'MEMBER')
                              AND NOT has_table_privilege(c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER')
                              AND NOT has_any_column_privilege(c.oid, 'INSERT, UPDATE')
                              AND NOT has_column_privilege(c.oid, 'evidence_id', 'SELECT')
                        ),
                        EXISTS (
                            SELECT 1 FROM pg_catalog.pg_class c
                            WHERE c.oid IN (
                                pg_catalog.to_regclass('saas_control.tenants'),
                                pg_catalog.to_regclass('saas_control.tenant_placements'),
                                pg_catalog.to_regclass('saas_control.tenant_user_roles')
                            ) AND (
                                pg_catalog.pg_has_role(c.relowner, 'MEMBER')
                                OR pg_catalog.has_table_privilege(c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER')
                                OR pg_catalog.has_any_column_privilege(c.oid, 'INSERT, UPDATE')
                            )
                        ),
                        EXISTS (
                            SELECT 1 FROM pg_catalog.pg_class c
                            WHERE c.oid IN (
                                pg_catalog.to_regclass('matching_core.job_orders'),
                                pg_catalog.to_regclass('matching_core.staff_profiles'),
                                pg_catalog.to_regclass('matching_core.job_order_ai_staging'),
                                pg_catalog.to_regclass('matching_core.staff_ai_staging')
                            ) AND (
                                pg_catalog.pg_has_role(c.relowner, 'MEMBER')
                                OR pg_catalog.has_table_privilege(c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER')
                                OR pg_catalog.has_any_column_privilege(c.oid, 'INSERT, UPDATE')
                            )
                        ),
                        pg_catalog.has_function_privilege(
                            pg_catalog.to_regprocedure(
                                'matching_core.approve_ai_staging(text,uuid,uuid,bigint,jsonb,double precision[],double precision,text)'
                            ), 'EXECUTE'
                        ) IS TRUE,
                        NOT pg_catalog.pg_is_in_recovery()
                        AND EXISTS (
                            SELECT FROM pg_catalog.pg_roles r
                            WHERE r.rolname = 'staffmatch_fenced_runtime'
                              AND NOT (r.rolcanlogin OR r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication)
                              AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members m WHERE m.member = r.oid)
                              AND pg_catalog.pg_has_role(r.oid, 'USAGE')
                        )
                        AND NOT pg_catalog.has_function_privilege(
                            pg_catalog.to_regprocedure('saas_control.lock_shared_placement(uuid,bigint)'), 'EXECUTE'
                        )
                        AND EXISTS (
                            SELECT FROM pg_catalog.pg_proc p
                            WHERE p.oid = pg_catalog.to_regprocedure('saas_control.lock_routed_placement(uuid,bigint,text)')
                              AND p.prosecdef AND p.provolatile = 'v'
                              AND NOT pg_catalog.pg_has_role(p.proowner, 'MEMBER')
                              AND pg_catalog.has_function_privilege(p.oid, 'EXECUTE')
                        )
                        AND NOT EXISTS (
                            SELECT FROM pg_catalog.pg_proc p
                            WHERE p.pronamespace = pg_catalog.to_regnamespace('saas_control')
                              AND p.proname IN (
                                  'prepare_stamp_cutover', 'seal_stamp_source', 'export_stamp_fence_receipt',
                                  'verify_stamp_target', 'activate_stamp_target', 'stamp_cutover_authenticator',
                                  'valid_stamp_cutover_receipt'
                              )
                              AND pg_catalog.has_function_privilege(p.oid, 'EXECUTE')
                        )
                        AND (
                            SELECT count(*) = 7
                            FROM pg_catalog.pg_policy p JOIN pg_catalog.pg_class c ON c.oid = p.polrelid
                            WHERE c.oid = ANY(ARRAY[
                                pg_catalog.to_regclass('matching_core.job_orders'),
                                pg_catalog.to_regclass('matching_core.staff_profiles'),
                                pg_catalog.to_regclass('matching_core.job_order_ai_staging'),
                                pg_catalog.to_regclass('matching_core.staff_ai_staging'),
                                pg_catalog.to_regclass('contract_finance.client_workplaces'),
                                pg_catalog.to_regclass('contract_finance.staff_org_unit_tenures'),
                                pg_catalog.to_regclass('contract_finance.staff_indefinite_employment_verifications')
                            ]) AND c.relrowsecurity AND c.relforcerowsecurity AND pg_catalog.row_security_active(c.oid)
                              AND NOT pg_catalog.pg_has_role(c.relowner, 'MEMBER')
                              AND NOT pg_catalog.has_table_privilege(c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER')
                              AND NOT pg_catalog.has_any_column_privilege(c.oid, 'INSERT, UPDATE')
                              AND p.polname = 'shared_placement_generation' AND NOT p.polpermissive AND p.polcmd = '*'
                              AND p.polroles = ARRAY[pg_catalog.to_regrole('staffmatch_fenced_runtime')::oid]
                        )
                        AND (
                            SELECT count(*) = 7
                            FROM pg_catalog.pg_trigger t
                            WHERE NOT t.tgisinternal AND t.tgenabled = 'A'
                              AND (
                                  (t.tgrelid = pg_catalog.to_regclass('saas_control.tenant_placements') AND
                                   t.tgname IN ('prepare_placement_generation', 'record_placement_generation', 'reject_placement_truncate',
                                                'protect_stamp_cutover_placement'))
                                  OR (t.tgrelid = pg_catalog.to_regclass('saas_control.placement_generation_history') AND
                                      t.tgname = 'reject_placement_truncate')
                                  OR (t.tgrelid = pg_catalog.to_regclass('saas_control.stamp_cutover_authority') AND
                                      t.tgname = 'advance_stamp_routing_authority')
                                  OR (t.tgrelid = pg_catalog.to_regclass('saas_control.stamp_cutover_plans') AND
                                      t.tgname = 'advance_stamp_routing_activation')
                              )
                        )
                        AND (
                            SELECT count(*) = 4 FROM pg_catalog.pg_class c
                            WHERE c.oid IN (
                                pg_catalog.to_regclass('saas_control.placement_generation_history'),
                                pg_catalog.to_regclass('saas_control.stamp_cutover_authority'),
                                pg_catalog.to_regclass('saas_control.stamp_cutover_plans'),
                                pg_catalog.to_regclass('saas_control.stamp_routing_guard')
                            )
                              AND NOT pg_catalog.pg_has_role(c.relowner, 'MEMBER')
                              AND NOT pg_catalog.has_table_privilege(c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER')
                              AND NOT pg_catalog.has_any_column_privilege(c.oid, 'SELECT, INSERT, UPDATE')
                        )
                        AND EXISTS (
                            SELECT FROM pg_catalog.pg_class c
                            WHERE c.oid = pg_catalog.to_regclass('saas_control.tenant_placements')
                              AND NOT pg_catalog.pg_has_role(c.relowner, 'MEMBER')
                              AND NOT pg_catalog.has_table_privilege(c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER')
                              AND NOT pg_catalog.has_any_column_privilege(c.oid, 'INSERT, UPDATE')
                        )
                     FROM pg_roles WHERE rolname = current_user",
                    &[],
                )
                .await
                .map_err(|err| HorizonDbError::QueryFailed(err.to_string()))?;
            if row.get::<_, bool>(0) {
                return Err(HorizonDbError::UnsafeDatabaseRole);
            }
            if !row.get::<_, bool>(1) {
                return Err(HorizonDbError::QueryFailed(
                    "Production candidate tables must enforce FORCE RLS".into(),
                ));
            }
            if !row.get::<_, bool>(2) {
                return Err(HorizonDbError::QueryFailed(
                    "Production requires migration 011 for verified short dispatch exceptions"
                        .into(),
                ));
            }
            if row.get::<_, bool>(3) {
                return Err(HorizonDbError::QueryFailed(
                    "Production runtime must not have access to the PII vault schema".into(),
                ));
            }
            if !row.get::<_, bool>(4) {
                return Err(HorizonDbError::QueryFailed(
                    "Production requires migration 016 with FORCE RLS and limited read-only runtime access to indefinite employment verifications"
                        .into(),
                ));
            }
            if row.get::<_, bool>(5) {
                return Err(HorizonDbError::QueryFailed(
                    "Production runtime must not own or have write privileges on tenant routing tables".into(),
                ));
            }
            validate_production_ai_privileges(row.get(6), row.get(7))?;
            if !row.get::<_, bool>(8) {
                return Err(HorizonDbError::QueryFailed(
                    "Production requires the routed placement generation fence (migrations 028–031 and runtime role grant)"
                        .into(),
                ));
            }
        }
        Ok(())
    }

    /// Read-only readiness probe for wire connectivity, schemas, and runtime privileges.
    /// Does NOT execute DDL/seed statements or mask connection failures.
    pub async fn probe_readiness(
        &self,
        mode: ExecutionMode,
    ) -> Result<HorizonDbReadinessReport, HorizonDbError> {
        let probe = self.run_connected(mode, |client| async move {
            self.inspect_readiness(&client, mode).await
        });
        tokio::time::timeout(READINESS_TIMEOUT, probe)
            .await
            .map_err(|_| HorizonDbError::ReadinessTimeout)?
    }

    async fn inspect_readiness(
        &self,
        client: &Client,
        mode: ExecutionMode,
    ) -> Result<HorizonDbReadinessReport, HorizonDbError> {
        Self::validate_runtime_client(client, mode).await?;
        let verified_schemas = verified_schemas(client).await?;

        let missing: Vec<String> = REQUIRED_HORIZON_SCHEMAS
            .iter()
            .filter(|req| !verified_schemas.iter().any(|s| s == *req))
            .map(|s| (*s).to_string())
            .collect();

        if mode == ExecutionMode::Production && !missing.is_empty() {
            return Err(HorizonDbError::MissingRequiredSchemas(missing));
        }
        if mode == ExecutionMode::Production {
            let inaccessible: Vec<String> = client
                .query(
                    "SELECT name FROM (
                        SELECT name, has_schema_privilege(name, 'USAGE') AS permitted
                        FROM unnest(ARRAY['saas_control', 'industry_master', 'matching_core', 'contract_finance']) AS schemas(name)
                        UNION ALL
                        SELECT name, has_table_privilege(to_regclass(name), 'SELECT')
                        FROM unnest(ARRAY[
                            'saas_control.tenant_user_roles',
                            'industry_master.m_jis_prefectures', 'industry_master.m_jis_municipalities',
                            'industry_master.m_station_travel_matrix', 'industry_master.m_mhlw_occupations',
                            'matching_core.job_orders', 'matching_core.staff_profiles',
                            'matching_core.job_order_ai_staging', 'matching_core.staff_ai_staging',
                            'matching_core.v_published_job_order_ai', 'matching_core.v_published_staff_ai',
                            'contract_finance.client_workplaces', 'contract_finance.staff_org_unit_tenures'
                        ]) AS relations(name)
                        UNION ALL
                        SELECT 'saas_control.tenants.' || name,
                               has_column_privilege(to_regclass('saas_control.tenants'), name, 'SELECT')
                        FROM unnest(ARRAY['tenant_id', 'status']) AS columns(name)
                        UNION ALL
                        SELECT 'contract_finance.staff_indefinite_employment_verifications.' || name,
                               has_column_privilege(
                                   to_regclass('contract_finance.staff_indefinite_employment_verifications'), name, 'SELECT'
                               )
                        FROM unnest(ARRAY[
                            'tenant_id', 'branch_id', 'staff_id', 'workplace_id', 'org_unit_id',
                            'verified_at', 'valid_from', 'expires_on', 'revoked_at'
                        ]) AS columns(name)
                        UNION ALL
                        SELECT name, has_function_privilege(to_regprocedure(name), 'EXECUTE')
                        FROM unnest(ARRAY[
                            'matching_core.bounded_dispatch_edges(uuid,uuid[])',
                            'matching_core.verified_dispatch_edges(uuid,uuid,uuid,uuid[])',
                            'matching_core.verified_dispatch_order_ids(uuid,uuid,uuid[])',
                            'matching_core.eligible_candidate_pairs(uuid,uuid,uuid[])',
                            'matching_core.fetch_eligible_candidate_edges(uuid,uuid,uuid,uuid[],integer)',
                            'matching_core.score_dispatch_candidates(uuid,uuid,uuid[],integer,matching_core.dispatch_pair[])',
                            'matching_core.valid_embedding_norm(double precision[])',
                            'matching_core.cosine_similarity_vec(double precision[],double precision[])',
                            'matching_core.bm25_lexical_score(text,text)',
                            'matching_core.eval_age_graph_compatibility(uuid,uuid,uuid)'
                        ]) AS functions(name)
                    ) AS required
                    WHERE permitted IS NOT TRUE
                    ORDER BY name",
                    &[],
                )
                .await
                .map_err(|err| HorizonDbError::QueryFailed(err.to_string()))?
                .into_iter()
                .map(|row| row.get(0))
                .collect();
            if !inaccessible.is_empty() {
                return Err(HorizonDbError::QueryFailed(format!(
                    "Missing production database dependencies or runtime grants: {}",
                    inaccessible.join(", ")
                )));
            }
        }

        let schemas_verified = missing.is_empty();
        Ok(HorizonDbReadinessReport {
            execution_mode: mode.as_str().to_string(),
            connected: true,
            tls_mode: self.ssl_mode.clone(),
            schemas_verified,
            verified_schemas,
            wire_status_code: "CONNECTED_POSTGRES_WIRE_VERIFIED".to_string(),
            error_detail: if missing.is_empty() {
                None
            } else {
                Some(format!("Missing schemas: {}", missing.join(", ")))
            },
        })
    }

    /// Explicit schema & seed migration runner that propagates every I/O and SQL error.
    pub async fn run_migrations(
        &self,
        mode: ExecutionMode,
    ) -> Result<MigrationReport, HorizonDbError> {
        let mut migration_repo = self.clone();
        if mode == ExecutionMode::Production {
            migration_repo.explicit_connection_url = Some(
                std::env::var("HORIZONDB_MIGRATION_URL")
                    .ok()
                    .filter(|url| !url.is_empty())
                    .ok_or(HorizonDbError::NotConfigured)?,
            );
        }
        let client = migration_repo.connect(mode).await?;
        apply_sql_directory(&client, "db/migrations").await?;
        if mode.is_demo() {
            apply_sql_directory(&client, "db/seeds").await?;
        }

        Ok(MigrationReport {
            ddl_applied: true,
            seed_applied: mode.is_demo(),
            verified_schemas: verified_schemas(&client).await?,
        })
    }

    /// Reports PostgreSQL connectivity, not the state of any Azure resource.
    pub async fn describe_wire_state(&self, mode: ExecutionMode) -> String {
        match self.probe_readiness(mode).await {
            Ok(report) => report.wire_status_code,
            Err(HorizonDbError::NotConfigured) => match mode {
                ExecutionMode::Production => "DISCONNECTED".to_string(),
                ExecutionMode::Demo => "DEMO_IN_MEMORY_MODE".to_string(),
            },
            Err(err) => {
                tracing::warn!(%err, "PostgreSQL wire probe failed");
                "DISCONNECTED".to_string()
            }
        }
    }

    pub fn build_demo_architecture(
        &self,
        tenant_id: &str,
        wire_state: &str,
    ) -> HorizonDbCoreStatus {
        let staging_records = vec![
            AiStagingRecord {
                entity_type: "job_order_ai_staging".into(),
                entity_id: "job-3001".into(),
                entity_code: "JOB-TYO-3001".into(),
                model_version: "text-embedding-3-large@2026-02".into(),
                validation_status: "PUBLISHED".into(),
                validation_errors: vec![],
                visible_in_published_view: true,
                generated_at: "2026-04-15T08:00:00Z".into(),
                published_at: Some("2026-04-15T08:00:02Z".into()),
            },
            AiStagingRecord {
                entity_type: "job_order_ai_staging".into(),
                entity_id: "job-3002".into(),
                entity_code: "JOB-TYO-3002".into(),
                model_version: "text-embedding-3-large@2026-02".into(),
                validation_status: "PUBLISHED".into(),
                validation_errors: vec![],
                visible_in_published_view: true,
                generated_at: "2026-04-15T08:05:00Z".into(),
                published_at: Some("2026-04-15T08:05:01Z".into()),
            },
            AiStagingRecord {
                entity_type: "staff_ai_staging".into(),
                entity_id: "stf-1001".into(),
                entity_code: "STF-TYO-1001".into(),
                model_version: "text-embedding-3-large@2026-02".into(),
                validation_status: "PUBLISHED".into(),
                validation_errors: vec![],
                visible_in_published_view: true,
                generated_at: "2026-04-15T08:10:00Z".into(),
                published_at: Some("2026-04-15T08:10:01Z".into()),
            },
            AiStagingRecord {
                entity_type: "job_order_ai_staging".into(),
                entity_id: "job-3004-prohibited".into(),
                entity_code: "JOB-PRH-3004".into(),
                model_version: "text-embedding-3-large@2026-02".into(),
                validation_status: "QUARANTINED".into(),
                validation_errors: vec![
                    "Statutory Guardrail Block: 労働者派遣法第4条第1項第2号（建設業務）のため Publication Gate で自動検疫・公開遮断"
                        .into(),
                ],
                visible_in_published_view: false,
                generated_at: "2026-04-15T08:15:00Z".into(),
                published_at: None,
            },
        ];

        let durable_workflows = vec![
            DurableWorkflowInstance {
                workflow_id: "wf-consent-5001".into(),
                tenant_id: tenant_id.to_string(),
                workflow_type: "ConsentWorkflow".into(),
                subject_id: "intro-5001".into(),
                subject_label: "小* 真由美 × 丸の内グローバル通商（紹介予定派遣同意＆選考調整）"
                    .into(),
                current_state: "AwaitingInterviewSlotConfirmation".into(),
                wake_at: "2026-04-20T09:00:00Z".into(),
                retry_count: 0,
                state_payload: serde_json::json!({
                    "step": "CandidateConsented",
                    "sla_timer_hours": 48,
                    "working_conditions_notice_article34": "GENERATED"
                }),
            },
            DurableWorkflowInstance {
                workflow_id: "wf-conflict-1005".into(),
                tenant_id: tenant_id.to_string(),
                workflow_type: "ConflictAlertWorkflow".into(),
                subject_id: "stf-1005-conflict".into(),
                subject_label:
                    "渡* 拓海 × メトロポリタンフィンテック（3年抵触日1,095日到達アラート）".into(),
                current_state: "ConflictLimitReached_HardBlocked".into(),
                wake_at: "2026-04-16T00:00:00Z".into(),
                retry_count: 0,
                state_payload: serde_json::json!({
                    "cumulative_days": 1095,
                    "remaining_days": 0,
                    "action_required": "派遣先への直接雇用申込義務（派遣法第40条の4）または別派遣先への配置転換"
                }),
            },
            DurableWorkflowInstance {
                workflow_id: "wf-docaudit-3001".into(),
                tenant_id: tenant_id.to_string(),
                workflow_type: "DocumentAuditWorkflow".into(),
                subject_id: "CNT-DSP-2026-0001".into(),
                subject_label:
                    "個別契約書 CNT-DSP-2026-0001 & 就業条件明示書 CNT-EMP-2026-0001 整合性監査"
                        .into(),
                current_state: "Verified_ZeroDiscrepancy".into(),
                wake_at: "2026-05-01T00:00:00Z".into(),
                retry_count: 0,
                state_payload: serde_json::json!({
                    "article26_16_items_complete": true,
                    "article34_working_conditions_delivered": true,
                    "margin_ratio_pct": 30.2
                }),
            },
        ];

        let contracts_and_finance = self.build_contract_finance_overview(tenant_id);

        HorizonDbCoreStatus {
            architecture_source: "demo_configuration_and_fixtures".into(),
            azure_resource_verified: false,
            resource_type: "Microsoft.HorizonDb/clusters".into(),
            api_version: "2026-10-01-preview".into(),
            cluster_name: self.cluster_name.clone(),
            resource_group: self.resource_group.clone(),
            pool_name: self.pool_name.clone(),
            parameter_group_name: self.parameter_group_name.clone(),
            primary_endpoint: self.primary_endpoint.clone(),
            readonly_replica_endpoint: self.readonly_endpoint.clone(),
            pg_version: "17".into(),
            storage_zone_gb: 128,
            compute_vcores: 2,
            wire_protocol_driver: "tokio-postgres 0.7 (PostgreSQL 17 Wire Protocol)".into(),
            wire_connection_state: wire_state.to_string(),
            logical_schemas: vec![
                HorizonLogicalSchemaSummary {
                    schema_name: "saas_control".into(),
                    purpose_ja: "SaaS テナント制御・Deployment Stamp ルーティング・世代番号 (placement_generation) フェンシング".into(),
                    tables_and_views: vec![
                        "saas_control.tenants".into(),
                        "saas_control.tenant_placements".into(),
                        "saas_control.tenant_user_roles".into(),
                    ],
                    rls_force_enabled: true,
                    row_count_estimate: 7,
                },
                HorizonLogicalSchemaSummary {
                    schema_name: "industry_master".into(),
                    purpose_ja: "JIS X 0401/0402 都道府県・市区町村、全国鉄道駅・所要時間行列、厚労省/ISCO職種、労働法規ルールブック".into(),
                    tables_and_views: vec![
                        "industry_master.m_jis_prefectures (47)".into(),
                        "industry_master.m_jis_municipalities".into(),
                        "industry_master.m_rail_stations".into(),
                        "industry_master.m_station_travel_matrix".into(),
                        "industry_master.m_mhlw_occupations".into(),
                        "industry_master.m_labor_law_rules".into(),
                    ],
                    rls_force_enabled: false,
                    row_count_estimate: 96,
                },
                HorizonLogicalSchemaSummary {
                    schema_name: "pii_vault".into(),
                    purpose_ja: "PII 分離テーブルと、同意・JIT 承認を確認する検証用開示 RPC（本番未公開）".into(),
                    tables_and_views: vec![
                        "pii_vault.staff_pii_identities".into(),
                        "pii_vault.staff_reveal_authorizations".into(),
                        "pii_vault.pii_access_audit_ledger".into(),
                        "pii_vault.reveal_staff_contact()".into(),
                    ],
                    rls_force_enabled: true,
                    row_count_estimate: 14,
                },
                HorizonLogicalSchemaSummary {
                    schema_name: "matching_core".into(),
                    purpose_ja: "業務コア・AI Staging & Publication Gate・5モデル Hybrid RRF 関数・pg_durable ワークフロー".into(),
                    tables_and_views: vec![
                        "matching_core.staff_profiles".into(),
                        "matching_core.job_orders".into(),
                        "matching_core.job_order_ai_staging".into(),
                        "matching_core.staff_ai_staging".into(),
                        "matching_core.v_published_job_order_ai (VIEW)".into(),
                        "matching_core.v_published_staff_ai (VIEW)".into(),
                        "matching_core.fetch_eligible_candidate_edges()".into(),
                        "matching_core.durable_workflow_instances".into(),
                    ],
                    rls_force_enabled: true,
                    row_count_estimate: 38,
                },
                HorizonLogicalSchemaSummary {
                    schema_name: "contract_finance".into(),
                    purpose_ja: "三者間契約（労働者派遣法第26条 個別契約・第34条 就業条件明示・労基法第15条 雇用契約）・3年抵触日台帳・売掛(AR)/給与買掛(AP)".into(),
                    tables_and_views: vec![
                        "contract_finance.client_workplaces".into(),
                        "contract_finance.staff_org_unit_tenures".into(),
                        "contract_finance.individual_dispatch_contracts".into(),
                        "contract_finance.employment_contracts".into(),
                        "contract_finance.ar_receivable_ledger".into(),
                        "contract_finance.ap_payroll_obligations".into(),
                        "contract_finance.reconciliation_quarantine".into(),
                    ],
                    rls_force_enabled: true,
                    row_count_estimate: 18,
                },
            ],
            ai_publication_gate: PublicationGateSummary {
                invariant_rule: "INV-PUB-GATE: Only rows with validation_status = 'PUBLISHED' in *_ai_staging are exposed via v_published_*_ai to the matching solver".into(),
                job_staging_views: vec![
                    "matching_core.v_published_job_order_ai".into(),
                    "matching_core.v_published_staff_ai".into(),
                ],
                published_records_count: 3,
                quarantined_or_pending_count: 1,
                staging_records,
            },
            hybrid_rrf_function: "matching_core.fetch_eligible_candidate_edges(p_tenant_id, p_job_id, p_top_k)".into(),
            pii_vault_rpc: "pii_vault.reveal_staff_contact(p_staff_id, p_proposal_id, p_purpose_code, p_jit_approval_id) SECURITY DEFINER (fixture only)".into(),
            durable_workflows,
            contracts_and_finance,
        }
    }

    pub fn build_contract_finance_overview(&self, tenant_id: &str) -> ContractFinanceOverview {
        let dispatch_contracts = vec![
            DispatchContractRecord {
                dispatch_contract_id: "c1000001-0000-0000-0000-000000000001".into(),
                tenant_id: tenant_id.to_string(),
                contract_number: "CNT-DSP-2026-0001".into(),
                client_name: "メトロポリタンフィンテック株式会社".into(),
                workplace_name: "大手町フィナンシャルタワー 18F 決済基盤開発部".into(),
                org_unit_name: "決済システム開発第一課".into(),
                job_id: "job-3001".into(),
                start_date: "2026-05-01".into(),
                end_date: "2026-10-31".into(),
                billing_rate_hourly_yen: 4800,
                wage_hourly_yen: 3350,
                margin_ratio_pct: 30.2,
                max_overtime_hours_month: 30.0,
                safety_hygiene_terms: "VDT作業連続1時間につき10分小休止・メンタルヘルス窓口設置"
                    .into(),
                contract_status: "active".into(),
                employment_contract_number: "CNT-EMP-2026-0001".into(),
                conflict_date_notice_confirmed: true,
            },
            DispatchContractRecord {
                dispatch_contract_id: "c1000001-0000-0000-0000-000000000002".into(),
                tenant_id: tenant_id.to_string(),
                contract_number: "CNT-DSP-2026-0002".into(),
                client_name: "丸の内グローバル通商株式会社".into(),
                workplace_name: "丸の内グローバルビルディング 12F 国際物流本部".into(),
                org_unit_name: "国際貿易業務第一部".into(),
                job_id: "job-3003".into(),
                start_date: "2026-05-01".into(),
                end_date: "2026-10-31".into(),
                billing_rate_hourly_yen: 3100,
                wage_hourly_yen: 2100,
                margin_ratio_pct: 32.3,
                max_overtime_hours_month: 15.0,
                safety_hygiene_terms: "OA機器作業衛生基準準拠・紹介予定派遣6ヶ月満了時直接採用審査"
                    .into(),
                contract_status: "active".into(),
                employment_contract_number: "CNT-EMP-2026-0002".into(),
                conflict_date_notice_confirmed: true,
            },
        ];

        let ar_receivables = vec![
            ArReceivableRecord {
                ar_id: "ar-202605-001".into(),
                tenant_id: tenant_id.to_string(),
                dispatch_contract_id: "c1000001-0000-0000-0000-000000000001".into(),
                client_name: "メトロポリタンフィンテック株式会社".into(),
                billing_month: "2026-05".into(),
                billable_minutes: 9600,
                subtotal_yen: 768_000,
                consumption_tax_yen: 76_800,
                total_invoiced_yen: 844_800,
                due_date: "2026-06-30".into(),
                invoice_status: "issued".into(),
            },
            ArReceivableRecord {
                ar_id: "ar-202605-002".into(),
                tenant_id: tenant_id.to_string(),
                dispatch_contract_id: "c1000001-0000-0000-0000-000000000002".into(),
                client_name: "丸の内グローバル通商株式会社".into(),
                billing_month: "2026-05".into(),
                billable_minutes: 9000,
                subtotal_yen: 465_000,
                consumption_tax_yen: 46_500,
                total_invoiced_yen: 511_500,
                due_date: "2026-06-30".into(),
                invoice_status: "issued".into(),
            },
        ];

        let ap_payrolls = vec![
            ApPayrollRecord {
                ap_id: "ap-202605-001".into(),
                tenant_id: tenant_id.to_string(),
                staff_id: "stf-1001".into(),
                staff_masked_name: "山* 太郎 (STF-TYO-1001)".into(),
                pay_period: "2026-05".into(),
                worked_minutes: 9600,
                gross_pay_yen: 536_000,
                social_insurance_deduction_yen: 76_100,
                withholding_tax_yen: 18_900,
                net_pay_yen: 441_000,
                payment_date: "2026-06-15".into(),
                payroll_status: "approved".into(),
            },
            ApPayrollRecord {
                ap_id: "ap-202605-002".into(),
                tenant_id: tenant_id.to_string(),
                staff_id: "stf-1004".into(),
                staff_masked_name: "小* 真由美 (STF-TYO-1004)".into(),
                pay_period: "2026-05".into(),
                worked_minutes: 9000,
                gross_pay_yen: 315_000,
                social_insurance_deduction_yen: 44_700,
                withholding_tax_yen: 8_300,
                net_pay_yen: 262_000,
                payment_date: "2026-06-15".into(),
                payroll_status: "approved".into(),
            },
        ];

        let total_ar_subtotal: i64 = ar_receivables.iter().map(|r| r.subtotal_yen).sum();
        let total_ar_invoiced_yen: i64 = ar_receivables.iter().map(|r| r.total_invoiced_yen).sum();
        let total_ap_gross_yen: i64 = ap_payrolls.iter().map(|p| p.gross_pay_yen).sum();
        let lean4_margin_invariant_verified = dispatch_contracts
            .iter()
            .all(|c| c.billing_rate_hourly_yen > c.wage_hourly_yen);

        ContractFinanceOverview {
            tenant_id: tenant_id.to_string(),
            lean4_margin_invariant_verified,
            dispatch_contracts,
            ar_receivables,
            ap_payrolls,
            total_ar_invoiced_yen,
            total_ap_gross_yen,
            gross_profit_yen: total_ar_subtotal - total_ap_gross_yen,
        }
    }
}

async fn verified_schemas(client: &Client) -> Result<Vec<String>, HorizonDbError> {
    let rows = client.query(
        "SELECT nspname::text FROM pg_namespace \
         WHERE nspname IN ('saas_control', 'industry_master', 'pii_vault', 'matching_core', 'contract_finance') \
         ORDER BY nspname",
        &[],
    ).await.map_err(|err| HorizonDbError::QueryFailed(err.to_string()))?;
    Ok(rows
        .into_iter()
        .map(|row| row.get::<_, String>(0))
        .collect())
}

async fn apply_sql_directory(client: &Client, dir: &str) -> Result<(), HorizonDbError> {
    let io_error = |err: std::io::Error| HorizonDbError::MigrationIoError {
        path: dir.to_string(),
        detail: err.to_string(),
    };
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)
        .map_err(io_error)?
        .map(|entry| entry.map(|entry| entry.path()))
        .collect::<Result<_, _>>()
        .map_err(io_error)?;
    files.retain(|path| path.extension().is_some_and(|ext| ext == "sql"));
    files.sort_unstable();
    for path in files {
        let sql =
            std::fs::read_to_string(&path).map_err(|err| HorizonDbError::MigrationIoError {
                path: path.display().to_string(),
                detail: err.to_string(),
            })?;
        client
            .batch_execute(&sql)
            .await
            .map_err(|err| HorizonDbError::MigrationSqlError {
                step: path.display().to_string(),
                detail: err.to_string(),
            })?;
    }
    Ok(())
}

fn validate_production_ai_privileges(
    can_write: bool,
    can_approve: bool,
) -> Result<(), HorizonDbError> {
    if can_write {
        return Err(HorizonDbError::QueryFailed(
            "Production runtime must not own or have write privileges on AI sources or staging tables"
                .into(),
        ));
    }
    if can_approve {
        return Err(HorizonDbError::QueryFailed(
            "Production runtime must not have execute privileges on AI staging approval".into(),
        ));
    }
    Ok(())
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;

    #[test]
    fn lean4_production_ai_privileges_match() {
        #[derive(serde::Deserialize)]
        struct Case {
            can_write: bool,
            can_approve: bool,
            allowed: bool,
        }
        #[derive(serde::Deserialize)]
        struct Oracle {
            privileges: Vec<Case>,
        }
        let oracle: Oracle = serde_json::from_str(include_str!(
            "../../../contracts/lean-production-policy.json"
        ))
        .unwrap();
        let mut seen = std::collections::HashSet::new();
        for Case {
            can_write,
            can_approve,
            allowed,
        } in oracle.privileges
        {
            assert!(seen.insert((can_write, can_approve)));
            assert_eq!(
                validate_production_ai_privileges(can_write, can_approve).is_ok(),
                allowed,
                "can_write={can_write}, can_approve={can_approve}"
            );
        }
        assert_eq!(seen.len(), 4);
    }

    #[tokio::test]
    async fn production_mode_rejects_missing_db_and_disabled_tls() {
        let unconfigured = HorizonDbRepository::with_connection_config(None, "require");
        let res = unconfigured
            .probe_readiness(ExecutionMode::Production)
            .await;
        assert_eq!(res, Err(HorizonDbError::NotConfigured));

        let insecure_tls = HorizonDbRepository::with_connection_config(
            Some("host=127.0.0.1 port=1 user=postgres dbname=postgres sslmode=disable".to_string()),
            "require",
        );
        let tls_res = insecure_tls
            .probe_readiness(ExecutionMode::Production)
            .await;
        assert_eq!(
            tls_res,
            Err(HorizonDbError::TlsRequiredInProduction {
                current_ssl_mode: "disable".to_string()
            })
        );
    }

    #[tokio::test]
    async fn unreachable_db_reports_disconnected_without_error_details() {
        let unreachable = HorizonDbRepository::with_connection_config(
            Some(
                "host=127.0.0.1 port=1 user=postgres dbname=postgres connect_timeout=1".to_string(),
            ),
            "require",
        );
        let probe = unreachable.probe_readiness(ExecutionMode::Production).await;
        assert!(matches!(probe, Err(HorizonDbError::ConnectionFailed(_))));

        assert_eq!(
            unreachable.describe_wire_state(ExecutionMode::Demo).await,
            "DISCONNECTED"
        );
    }

    async fn stalled_postgres() -> (HorizonDbRepository, impl Future<Output = Vec<u8>>) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let repo = HorizonDbRepository::with_connection_config(
            Some(format!(
                "host=127.0.0.1 port={port} user=fixture dbname=fixture sslmode=disable"
            )),
            "disable",
        );
        let server = async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let len = socket.read_u32().await.unwrap() as usize;
            let mut startup = [0; 512];
            socket.read_exact(&mut startup[..len - 4]).await.unwrap();
            // Send AuthenticationOk and ReadyForQuery, then leave the query unanswered.
            socket
                .write_all(b"R\0\0\0\x08\0\0\0\0Z\0\0\0\x05I")
                .await
                .unwrap();
            let mut requests = Vec::new();
            socket.read_to_end(&mut requests).await.unwrap();
            requests
        };
        (repo, server)
    }

    #[tokio::test]
    async fn readiness_timeout_closes_connection_stalled_after_startup() {
        let (repo, server) = stalled_postgres().await;
        let test_deadline = Duration::from_secs(8);
        let (probe, requests) = tokio::join!(
            tokio::time::timeout(test_deadline, repo.probe_readiness(ExecutionMode::Demo)),
            tokio::time::timeout(test_deadline, server)
        );
        assert_eq!(
            probe.expect("readiness must return even if a probe query stalls"),
            Err(HorizonDbError::ReadinessTimeout)
        );
        let requests = requests.expect("a timed-out probe must close its connection");
        assert!(requests
            .windows(b"FROM pg_namespace".len())
            .any(|bytes| bytes == b"FROM pg_namespace"));
    }

    #[tokio::test]
    async fn runtime_timeout_closes_connection_stalled_after_startup() {
        let (repo, server) = stalled_postgres().await;
        const QUERY: &str = "SELECT 1";
        let request = repo.with_runtime_client(ExecutionMode::Demo, |client| async move {
            client.simple_query(QUERY).await
        });
        let test_deadline = RUNTIME_DB_TIMEOUT + Duration::from_secs(3);
        let (result, requests) = tokio::join!(
            tokio::time::timeout(test_deadline, request),
            tokio::time::timeout(test_deadline, server)
        );
        assert!(matches!(
            result.expect("an unanswered runtime query must finish"),
            Err(HorizonDbError::RuntimeOperationTimeout)
        ));
        let requests = requests.expect("a timed-out runtime operation must close its connection");
        assert!(requests
            .windows(QUERY.len())
            .any(|bytes| bytes == QUERY.as_bytes()));
    }

    #[test]
    fn connected_wire_state_does_not_verify_the_configured_topology() {
        let mut repo = HorizonDbRepository::with_connection_config(None, "require");
        repo.cluster_name = Some("configured-name".into());
        repo.readonly_endpoint = Some("replica.example.invalid".into());
        let status =
            repo.build_demo_architecture("demo-tenant", "CONNECTED_POSTGRES_WIRE_VERIFIED");

        assert_eq!(
            status.wire_connection_state,
            "CONNECTED_POSTGRES_WIRE_VERIFIED"
        );
        assert_eq!(status.cluster_name.as_deref(), Some("configured-name"));
        assert_eq!(
            status.readonly_replica_endpoint.as_deref(),
            Some("replica.example.invalid")
        );
        assert_eq!(
            status.architecture_source,
            "demo_configuration_and_fixtures"
        );
        assert!(!status.azure_resource_verified);
    }
}
