#![cfg_attr(all(test, coverage_nightly), feature(coverage_attribute))]

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use staff_matching_domain::{AppRole, Decision, IsolationMode, PiiClass};
use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Request context evaluated by the Lean 4–verified access decision function.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccessContext {
    pub caller_tenant: u32,
    pub target_tenant: u32,
    pub isolation_mode: IsolationMode,
    pub caller_stamp: u32,
    pub target_stamp: u32,
    pub role: AppRole,
    pub pii_class: PiiClass,
    pub has_jit_ticket: bool,
    pub reveals_in_15m: u32,
    pub velocity_cap: u32,
}

/// Formal tenant isolation check (`INV-TENANT-01`).
/// Matches `StaffMatchingSpec.TenancyAndPii.canAccessResource` in Lean 4.
pub fn can_access_resource(ctx: &AccessContext) -> bool {
    match ctx.isolation_mode {
        IsolationMode::SharedPoolRls => ctx.caller_tenant == ctx.target_tenant,
        IsolationMode::DeploymentStamp => {
            ctx.caller_tenant == ctx.target_tenant && ctx.caller_stamp == ctx.target_stamp
        }
    }
}

/// Demo role, JIT, and velocity policy. The Lean oracle is checked separately by `can_reveal_pii_lean`.
pub fn evaluate_pii_access(ctx: &AccessContext) -> Decision {
    if ctx.caller_tenant != ctx.target_tenant {
        return Decision::DenyCrossTenant;
    }
    if ctx.isolation_mode == IsolationMode::DeploymentStamp && ctx.caller_stamp != ctx.target_stamp
    {
        return Decision::DenyStampMismatch;
    }
    match ctx.pii_class {
        PiiClass::ClassC => Decision::Allow,
        PiiClass::ClassB => match ctx.role {
            AppRole::FabricAnalyticsReader => Decision::DenyFabricPiiProhibited,
            AppRole::Operator | AppRole::BranchManager => {
                if ctx.reveals_in_15m < ctx.velocity_cap {
                    Decision::Allow
                } else {
                    Decision::DenyVelocityLimitExceeded
                }
            }
            AppRole::ComplianceOfficer | AppRole::SecurityAdmin => {
                if ctx.has_jit_ticket || ctx.reveals_in_15m < ctx.velocity_cap {
                    Decision::Allow
                } else {
                    Decision::DenyVelocityLimitExceeded
                }
            }
        },
        PiiClass::ClassA => match ctx.role {
            AppRole::FabricAnalyticsReader => Decision::DenyFabricPiiProhibited,
            AppRole::Operator | AppRole::BranchManager => Decision::DenyInsufficientRole,
            AppRole::ComplianceOfficer | AppRole::SecurityAdmin => {
                if ctx.has_jit_ticket {
                    Decision::Allow
                } else {
                    Decision::DenyMissingJitTicket
                }
            }
        },
    }
}

const VELOCITY_WINDOW: Duration = Duration::from_secs(15 * 60);
type RevealTimes = HashMap<(String, String), VecDeque<Instant>>;

/// In-memory, rolling 15-minute contact reveal budget per `(tenant_id, operator_id)`.
#[derive(Debug, Clone)]
pub struct VelocityLimiter {
    velocity_cap: u32,
    reveals: Arc<Mutex<RevealTimes>>,
}

impl VelocityLimiter {
    pub fn new(velocity_cap: u32) -> Self {
        Self {
            velocity_cap,
            reveals: Arc::new(Mutex::new(HashMap::new())),
        }
    }

    /// Apply the demo policy and record allowed contact disclosures atomically.
    pub fn evaluate_reveal(
        &self,
        tenant_id: &str,
        operator_id: &str,
        ctx: AccessContext,
    ) -> (Decision, u32) {
        self.evaluate_reveal_with_clock(tenant_id, operator_id, ctx, Instant::now)
    }

    fn evaluate_reveal_with_clock(
        &self,
        tenant_id: &str,
        operator_id: &str,
        mut ctx: AccessContext,
        clock: impl FnOnce() -> Instant,
    ) -> (Decision, u32) {
        let mut reveals = self.reveals.lock().expect("velocity lock poisoned");
        let now = clock();
        let key = (tenant_id.to_string(), operator_id.to_string());
        let count = reveals.get_mut(&key).map_or(0, |timestamps| {
            while timestamps
                .front()
                .is_some_and(|then| now.duration_since(*then) >= VELOCITY_WINDOW)
            {
                timestamps.pop_front();
            }
            u32::try_from(timestamps.len()).unwrap_or(u32::MAX)
        });
        ctx.reveals_in_15m = count;
        ctx.velocity_cap = self.velocity_cap;
        let decision = if ctx.role == AppRole::SecurityAdmin {
            Decision::DenyInsufficientRole
        } else {
            evaluate_pii_access(&ctx)
        };
        if decision == Decision::Allow && ctx.pii_class == PiiClass::ClassB {
            reveals.entry(key).or_default().push_back(now);
            (decision, count.saturating_add(1))
        } else {
            if count == 0 {
                reveals.remove(&key);
            }
            (decision, count)
        }
    }

    pub fn velocity_cap(&self) -> u32 {
        self.velocity_cap
    }
}

/// Demo audit entry whose SHA-256 digest covers the metadata and the previous digest.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditChainRecord {
    pub seq: u64,
    pub tenant_id: String,
    pub operator_id: String,
    pub role: AppRole,
    pub target_staff_id: String,
    pub pii_class: PiiClass,
    pub jit_ticket_id: Option<String>,
    pub decision: Decision,
    pub reveal_count_15m: u32,
    pub prev_hash: String,
    pub current_hash: String,
    pub created_at: DateTime<Utc>,
}

impl AuditChainRecord {
    fn compute_hash(&self) -> String {
        let payload = (
            "staffmatch-demo-audit-v1",
            self.seq,
            &self.tenant_id,
            &self.operator_id,
            self.role,
            &self.target_staff_id,
            self.pii_class,
            self.jit_ticket_id.as_deref(),
            self.decision,
            self.reveal_count_15m,
            &self.prev_hash,
            self.created_at.timestamp(),
            self.created_at.timestamp_subsec_nanos(),
        );
        let bytes = serde_json::to_vec(&payload).expect("audit digest payload is serializable");
        hex::encode(Sha256::digest(bytes))
    }
}

#[derive(Debug, Clone, Default)]
pub struct AuditLedger {
    chains: Arc<Mutex<HashMap<String, Vec<AuditChainRecord>>>>,
}

pub struct AuditLedgerSummary {
    pub verified: bool,
    pub total_records: usize,
    pub denied_records: usize,
}

impl AuditLedger {
    pub fn new() -> Self {
        Self::default()
    }

    #[allow(clippy::too_many_arguments)]
    pub fn append(
        &self,
        tenant_id: &str,
        operator_id: &str,
        role: AppRole,
        target_staff_id: &str,
        pii_class: PiiClass,
        jit_ticket_id: Option<String>,
        decision: Decision,
        reveal_count_15m: u32,
    ) -> AuditChainRecord {
        let mut chains = self.chains.lock().expect("audit lock poisoned");
        let chain = chains.entry(tenant_id.to_string()).or_default();
        let seq = (chain.len() as u64) + 1;
        let prev_hash = chain
            .last()
            .map(|r| r.current_hash.clone())
            .unwrap_or_else(|| "0".repeat(64));
        let mut record = AuditChainRecord {
            seq,
            tenant_id: tenant_id.to_string(),
            operator_id: operator_id.to_string(),
            role,
            target_staff_id: target_staff_id.to_string(),
            pii_class,
            jit_ticket_id,
            decision,
            reveal_count_15m,
            prev_hash,
            current_hash: String::new(),
            created_at: Utc::now(),
        };
        record.current_hash = record.compute_hash();
        chain.push(record.clone());
        record
    }

    pub fn verify_integrity(&self) -> bool {
        let chains = self.chains.lock().expect("audit lock poisoned");
        chains
            .iter()
            .all(|(tenant, chain)| Self::verify_chain(tenant, chain))
    }

    fn verify_chain(tenant_id: &str, chain: &[AuditChainRecord]) -> bool {
        let genesis = "0".repeat(64);
        let mut expected_prev = genesis.as_str();
        for (index, rec) in chain.iter().enumerate() {
            if rec.tenant_id != tenant_id
                || rec.seq != index as u64 + 1
                || rec.prev_hash != expected_prev
                || rec.compute_hash() != rec.current_hash
            {
                return false;
            }
            expected_prev = &rec.current_hash;
        }
        true
    }

    pub fn tenant_snapshot(&self, tenant_id: &str) -> (Vec<AuditChainRecord>, bool) {
        let chain = self
            .chains
            .lock()
            .expect("audit lock poisoned")
            .get(tenant_id)
            .cloned()
            .unwrap_or_default();
        let verified = Self::verify_chain(tenant_id, &chain);
        (chain, verified)
    }

    pub fn summary(&self) -> AuditLedgerSummary {
        let chains = self.chains.lock().expect("audit lock poisoned");
        AuditLedgerSummary {
            verified: chains
                .iter()
                .all(|(tenant, chain)| Self::verify_chain(tenant, chain)),
            total_records: chains.values().map(Vec::len).sum(),
            denied_records: chains
                .values()
                .flatten()
                .filter(|r| r.decision != Decision::Allow)
                .count(),
        }
    }
}

/// Exact Lean 4 `PrincipalContext` and `StaffResource` check (`checkTenantIsolation` & `canRevealPii` in `TenancyAndPii.lean`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct LeanPrincipalContext {
    pub tenant_id: u32,
    pub stamp_id: u32,
    pub role: AppRole,
    pub has_candidate_consent: bool,
    pub has_valid_jit_ticket: bool,
    pub remaining_velocity_tokens: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct LeanStaffResource {
    pub resource_tenant_id: u32,
    pub resource_stamp_id: u32,
    pub staff_id: u32,
}

pub fn check_tenant_isolation_lean(
    mode: IsolationMode,
    ctx: &LeanPrincipalContext,
    res: &LeanStaffResource,
) -> bool {
    match mode {
        IsolationMode::SharedPoolRls => ctx.tenant_id == res.resource_tenant_id,
        IsolationMode::DeploymentStamp => {
            ctx.tenant_id == res.resource_tenant_id && ctx.stamp_id == res.resource_stamp_id
        }
    }
}

pub fn is_role_authorized_for_pii_lean(ctx: &LeanPrincipalContext) -> bool {
    match ctx.role {
        AppRole::Operator => ctx.has_candidate_consent,
        AppRole::BranchManager => ctx.has_valid_jit_ticket,
        AppRole::ComplianceOfficer => ctx.has_valid_jit_ticket,
        AppRole::SecurityAdmin => false,
        AppRole::FabricAnalyticsReader => false,
    }
}

pub fn can_reveal_pii_lean(
    mode: IsolationMode,
    ctx: &LeanPrincipalContext,
    res: &LeanStaffResource,
) -> bool {
    check_tenant_isolation_lean(mode, ctx, res)
        && ctx.remaining_velocity_tokens > 0
        && is_role_authorized_for_pii_lean(ctx)
}

/// Short-window balance after an otherwise authorized reveal, or `None` if either window is full.
pub fn pii_reveal_quota_after(used_15m: u32, used_24h: u32) -> Option<u32> {
    (used_15m < 15 && used_24h < 60).then(|| 14 - used_15m)
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod audit_chain_oracle_tests;

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use serde::Deserialize;
    use std::collections::HashSet;
    use std::fs;
    use std::path::PathBuf;

    #[derive(Debug, Deserialize)]
    struct LeanOracleFile {
        pii_vectors_count: usize,
        pii_vectors: Vec<LeanPiiVector>,
        pii_quota_vectors_count: usize,
        pii_quota_vectors: Vec<LeanPiiQuotaVector>,
    }

    #[derive(Debug, Deserialize)]
    struct LeanPiiVector {
        case_id: usize,
        mode: String,
        principal_tenant: u32,
        principal_stamp: u32,
        resource_tenant: u32,
        resource_stamp: u32,
        role: String,
        consent: bool,
        jit_ticket: bool,
        velocity_tokens: u32,
        expected_isolation_ok: bool,
        expected_pii_reveal_ok: bool,
    }

    #[derive(Debug, Deserialize)]
    struct LeanPiiQuotaVector {
        case_id: usize,
        role: String,
        used_15m: u32,
        used_24h: u32,
        expected_remaining_15m_quota: Option<u32>,
    }

    #[derive(Debug, Deserialize)]
    struct SharedPiiOracle {
        schema_version: u32,
        case_count: usize,
        cases: Vec<SharedPiiVector>,
    }

    #[derive(Debug, Deserialize)]
    struct SharedPiiVector {
        case_id: usize,
        principal_tenant: u32,
        resource_tenant: u32,
        role: String,
        consent: bool,
        jit_ticket: bool,
        used_15m: u32,
        used_24h: u32,
        expected_isolation_ok: bool,
        // A denial must be explicit JSON null, not a missing expectation.
        #[serde(deserialize_with = "Deserialize::deserialize")]
        expected_remaining_15m_quota: Option<u32>,
    }

    fn load_lean_pii_oracle() -> LeanOracleFile {
        let mut oracle_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        oracle_path.push("../../contracts/lean-oracle-vectors.json");
        let raw = fs::read_to_string(&oracle_path)
            .expect("contracts/lean-oracle-vectors.json must exist (generated in Phase 0)");
        serde_json::from_str(&raw).expect("valid lean-oracle-vectors.json")
    }

    #[test]
    fn lean4_oracle_pii_vectors_match() {
        let oracle = load_lean_pii_oracle();

        assert_eq!(
            oracle.pii_vectors.len(),
            oracle.pii_vectors_count,
            "PII vector count must match the manifest"
        );

        let mut case_ids = HashSet::new();
        let mut inputs = HashSet::new();
        let mut shared_cases = 0;
        for v in &oracle.pii_vectors {
            let mode = match v.mode.as_str() {
                "SharedPoolRls" => {
                    assert_eq!(v.principal_stamp, 10, "Shared RLS uses a single stamp");
                    shared_cases += 1;
                    IsolationMode::SharedPoolRls
                }
                "DeploymentStamp" => {
                    assert!(matches!(v.principal_stamp, 10 | 20));
                    IsolationMode::DeploymentStamp
                }
                other => panic!("Unknown isolation_mode: {}", other),
            };
            let role = AppRole::from_lean_str(&v.role).expect("valid role");
            assert!(matches!(v.principal_tenant, 1 | 2));
            assert_eq!((v.resource_tenant, v.resource_stamp), (1, 10));
            assert!(v.velocity_tokens <= 15);
            assert!(case_ids.insert(v.case_id), "Duplicate case #{}", v.case_id);
            assert!(
                inputs.insert((
                    v.mode.as_str(),
                    v.principal_tenant,
                    v.principal_stamp,
                    role.to_lean_str(),
                    v.consent,
                    v.jit_ticket,
                    v.velocity_tokens,
                )),
                "Duplicate input in case #{}",
                v.case_id
            );
            let ctx = LeanPrincipalContext {
                tenant_id: v.principal_tenant,
                stamp_id: v.principal_stamp,
                role,
                has_candidate_consent: v.consent,
                has_valid_jit_ticket: v.jit_ticket,
                remaining_velocity_tokens: v.velocity_tokens,
            };
            let res = LeanStaffResource {
                resource_tenant_id: v.resource_tenant,
                resource_stamp_id: v.resource_stamp,
                staff_id: 5001,
            };

            let rust_iso_ok = check_tenant_isolation_lean(mode, &ctx, &res);
            assert_eq!(
                rust_iso_ok, v.expected_isolation_ok,
                "Vector #{} check_tenant_isolation mismatch",
                v.case_id
            );
            assert_eq!(
                can_access_resource(&AccessContext {
                    caller_tenant: v.principal_tenant,
                    target_tenant: v.resource_tenant,
                    isolation_mode: mode,
                    caller_stamp: v.principal_stamp,
                    target_stamp: v.resource_stamp,
                    ..operator_contact_context()
                }),
                v.expected_isolation_ok,
                "Vector #{} demo resource isolation mismatch",
                v.case_id
            );

            let rust_pii_ok = can_reveal_pii_lean(mode, &ctx, &res);
            assert_eq!(
                rust_pii_ok, v.expected_pii_reveal_ok,
                "Vector #{} can_reveal_pii mismatch",
                v.case_id
            );
        }
        assert_eq!(shared_cases, 640, "SharedPoolRls PII vectors");
        assert_eq!(
            oracle.pii_vectors.len() - shared_cases,
            1280,
            "DeploymentStamp PII vectors"
        );
    }

    #[test]
    fn lean4_oracle_pii_quota_vectors_match() {
        let oracle = load_lean_pii_oracle();
        assert_eq!(oracle.pii_quota_vectors_count, 72);
        assert_eq!(
            oracle.pii_quota_vectors.len(),
            oracle.pii_quota_vectors_count
        );

        let mut case_ids: HashSet<_> = oracle.pii_vectors.iter().map(|v| v.case_id).collect();
        let mut inputs = HashSet::new();
        for v in &oracle.pii_quota_vectors {
            let role = AppRole::from_lean_str(&v.role).expect("valid role");
            assert!(matches!(
                role,
                AppRole::Operator | AppRole::BranchManager | AppRole::ComplianceOfficer
            ));
            assert!(matches!(v.used_15m, 0 | 7 | 13 | 14 | 15 | 16));
            assert!((58..=61).contains(&v.used_24h));
            assert!(case_ids.insert(v.case_id), "Duplicate case #{}", v.case_id);
            assert!(inputs.insert((role.to_lean_str(), v.used_15m, v.used_24h)));
            assert_eq!(
                pii_reveal_quota_after(v.used_15m, v.used_24h),
                v.expected_remaining_15m_quota,
                "PII quota vector #{}",
                v.case_id
            );
        }
    }

    #[test]
    #[ignore = "requires STAFFMATCH_SHARED_PII_ORACLE_PATH pointing to Lean --shared-pii output"]
    fn lean4_shared_pii_policy_and_quota_match() {
        let path = std::env::var_os("STAFFMATCH_SHARED_PII_ORACLE_PATH")
            .expect("set STAFFMATCH_SHARED_PII_ORACLE_PATH to the generated oracle");
        let raw = fs::read_to_string(path).expect("read generated shared PII oracle");
        let oracle: SharedPiiOracle = serde_json::from_str(&raw).expect("valid shared PII oracle");
        assert_eq!(oracle.schema_version, 1);
        assert_eq!(oracle.cases.len(), oracle.case_count);
        assert_eq!(oracle.case_count, 5_440);

        let mode = IsolationMode::SharedPoolRls;
        let mut inputs = HashSet::new();
        for (index, v) in oracle.cases.iter().enumerate() {
            let id = v.case_id;
            assert_eq!(id, index + 1);
            let role = AppRole::from_lean_str(&v.role).expect("valid shared PII role");
            assert!(matches!(v.principal_tenant, 1 | 2), "case {id}");
            assert!(matches!(v.resource_tenant, 1 | 2), "case {id}");
            assert!(v.used_15m <= 16, "case {id}");
            assert!([v.used_15m, 59, 60, 61].contains(&v.used_24h), "case {id}");
            assert!(
                inputs.insert((
                    v.principal_tenant,
                    v.resource_tenant,
                    role.to_lean_str(),
                    v.consent,
                    v.jit_ticket,
                    v.used_15m,
                    v.used_24h,
                )),
                "duplicate shared PII input in case {id}"
            );

            let ctx = LeanPrincipalContext {
                tenant_id: v.principal_tenant,
                stamp_id: 10,
                role,
                has_candidate_consent: v.consent,
                has_valid_jit_ticket: v.jit_ticket,
                remaining_velocity_tokens: 15_u32.saturating_sub(v.used_15m),
            };
            let res = LeanStaffResource {
                resource_tenant_id: v.resource_tenant,
                resource_stamp_id: 10,
                staff_id: 5001,
            };
            assert_eq!(
                check_tenant_isolation_lean(mode, &ctx, &res),
                v.expected_isolation_ok,
                "shared isolation case {id}"
            );
            let remaining = if can_reveal_pii_lean(mode, &ctx, &res) {
                pii_reveal_quota_after(v.used_15m, v.used_24h)
            } else {
                None
            };
            assert_eq!(
                remaining, v.expected_remaining_15m_quota,
                "shared PII reveal and quota case {id}"
            );
        }
        println!(
            "Verified {} shared PII cases against Lean",
            oracle.case_count
        );
    }

    fn operator_contact_context() -> AccessContext {
        AccessContext {
            caller_tenant: 1,
            target_tenant: 1,
            isolation_mode: IsolationMode::SharedPoolRls,
            caller_stamp: 1,
            target_stamp: 1,
            role: AppRole::Operator,
            pii_class: PiiClass::ClassB,
            has_jit_ticket: false,
            reveals_in_15m: 0,
            velocity_cap: 20,
        }
    }

    #[test]
    fn lean4_demo_pii_matches_policy_and_disclosure_service() {
        #[derive(Debug, Deserialize)]
        struct Case {
            mode: IsolationMode,
            same_tenant: bool,
            same_stamp: bool,
            role: String,
            pii_class: String,
            jit: bool,
            used: u32,
            cap: u32,
            policy_decision: String,
            service_decision: String,
            count: u32,
        }
        const ENV: &str = "STAFFMATCH_DEMO_PII_ORACLE_PATH";
        let Some(path) = std::env::var_os(ENV) else {
            assert!(
                std::env::var_os("STAFFMATCH_REQUIRE_LEAN_ORACLES").is_none(),
                "required generated Lean oracle: set {ENV}"
            );
            return;
        };
        let cases: Vec<Case> = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
        let mut seen = HashSet::new();
        for case in cases {
            let role = AppRole::from_lean_str(&case.role).unwrap();
            let pii_class = PiiClass::from_lean_str(&case.pii_class).unwrap();
            assert!(seen.insert((
                case.mode.as_str(),
                case.same_tenant,
                case.same_stamp,
                role.to_lean_str(),
                case.pii_class.clone(),
                case.jit,
                case.used,
                case.cap,
            )));
            let ctx = AccessContext {
                caller_tenant: u32::from(case.same_tenant),
                target_tenant: 1,
                isolation_mode: case.mode,
                caller_stamp: u32::from(case.same_stamp),
                target_stamp: 1,
                role,
                pii_class,
                has_jit_ticket: case.jit,
                reveals_in_15m: case.used,
                velocity_cap: case.cap,
            };
            assert_eq!(
                evaluate_pii_access(&ctx).to_lean_str(),
                case.policy_decision,
                "{case:?}"
            );
            let limiter = VelocityLimiter::new(case.cap);
            let now = Instant::now();
            for count in 1..=case.used {
                let prior = AccessContext {
                    role: AppRole::ComplianceOfficer,
                    has_jit_ticket: true,
                    ..operator_contact_context()
                };
                assert_eq!(
                    limiter.evaluate_reveal_with_clock("tenant", "actor", prior, || now),
                    (Decision::Allow, count)
                );
            }
            let (decision, count) =
                limiter.evaluate_reveal_with_clock("tenant", "actor", ctx, || now);
            assert_eq!(
                (decision.to_lean_str(), count),
                (case.service_decision.as_str(), case.count),
                "{case:?}"
            );
        }
        assert_eq!(seen.len(), 960);
    }

    #[test]
    fn velocity_limiter_blocks_21st_class_b_reveal_and_audit_chain_verifies() {
        let limiter = VelocityLimiter::new(20);
        let ledger = AuditLedger::new();
        let tenant = "11111111-1111-1111-1111-111111111111";
        let operator = "op-001";
        let ctx = operator_contact_context();
        let now = Instant::now();

        for i in 0..20 {
            let (decision, new_count) =
                limiter.evaluate_reveal_with_clock(tenant, operator, ctx, || now);
            assert_eq!((decision, new_count), (Decision::Allow, i + 1));
            ledger.append(
                tenant,
                operator,
                AppRole::Operator,
                &format!("staff-{:03}", i),
                PiiClass::ClassB,
                None,
                decision,
                new_count,
            );
        }

        let (decision, count) = limiter.evaluate_reveal_with_clock(tenant, operator, ctx, || now);
        assert_eq!((decision, count), (Decision::DenyVelocityLimitExceeded, 20));
        ledger.append(
            tenant,
            operator,
            AppRole::Operator,
            "staff-021",
            PiiClass::ClassB,
            None,
            decision,
            count,
        );

        assert!(ledger.verify_integrity());
        assert_eq!(ledger.tenant_snapshot(tenant).0.len(), 21);
        let summary = ledger.summary();
        assert!(summary.verified);
        assert_eq!((summary.total_records, summary.denied_records), (21, 1));
    }

    #[test]
    fn audit_integrity_rejects_scope_and_chain_mismatches_independently_of_the_digest() {
        let ledger = AuditLedger::new();
        ledger.append(
            "tenant-a",
            "operator-a",
            AppRole::Operator,
            "staff-a",
            PiiClass::ClassB,
            None,
            Decision::Allow,
            1,
        );
        let (mut records, verified) = ledger.tenant_snapshot("tenant-a");
        assert!(verified);
        assert!(!AuditLedger::verify_chain("tenant-b", &records));

        records[0].seq = 2;
        records[0].current_hash = records[0].compute_hash();
        assert!(!AuditLedger::verify_chain("tenant-a", &records));

        records[0].seq = 1;
        records[0].prev_hash = "1".repeat(64);
        records[0].current_hash = records[0].compute_hash();
        assert!(!AuditLedger::verify_chain("tenant-a", &records));
    }

    #[test]
    fn audit_integrity_covers_the_recorded_timestamp() {
        let ledger = AuditLedger::new();
        ledger.append(
            "tenant-a",
            "operator-a",
            AppRole::Operator,
            "staff-a",
            PiiClass::ClassB,
            None,
            Decision::Allow,
            1,
        );
        let (snapshot, verified) = ledger.tenant_snapshot("tenant-a");
        assert!(verified);
        let snapshot_json = serde_json::to_vec(&snapshot).unwrap();
        let mut records: Vec<AuditChainRecord> = serde_json::from_slice(&snapshot_json).unwrap();
        assert!(AuditLedger::verify_chain("tenant-a", &records));
        records[0].created_at += chrono::TimeDelta::nanoseconds(1);
        ledger
            .chains
            .lock()
            .unwrap()
            .insert("tenant-a".into(), records);
        assert!(
            !ledger.verify_integrity(),
            "an altered timestamp must invalidate the audit chain"
        );
    }

    #[test]
    fn contact_reveal_budget_recovers_one_slot_at_a_time_after_fifteen_minutes() {
        let limiter = VelocityLimiter::new(2);
        let now = Instant::now();
        let later = Duration::from_secs(1);
        let fifteen_minutes = Duration::from_secs(900);
        let reveal = |after| {
            limiter
                .evaluate_reveal_with_clock("t1", "op1", operator_contact_context(), || now + after)
        };
        assert_eq!(reveal(Duration::ZERO), (Decision::Allow, 1));
        assert_eq!(reveal(later), (Decision::Allow, 2));
        assert_eq!(
            reveal(fifteen_minutes - Duration::from_nanos(1)),
            (Decision::DenyVelocityLimitExceeded, 2)
        );
        assert_eq!(reveal(fifteen_minutes), (Decision::Allow, 2));
        assert_eq!(
            reveal(fifteen_minutes),
            (Decision::DenyVelocityLimitExceeded, 2)
        );
        assert_eq!(reveal(fifteen_minutes + later), (Decision::Allow, 2));
    }

    #[test]
    fn simultaneous_contact_requests_use_only_the_available_slot() {
        let limiter = VelocityLimiter::new(1);
        let start = std::sync::Barrier::new(2);
        let request = || {
            start.wait();
            limiter.evaluate_reveal("t1", "op1", operator_contact_context())
        };
        let (first, second) = std::thread::scope(|scope| {
            let other = scope.spawn(request);
            (request(), other.join().unwrap())
        });
        let allow = (Decision::Allow, 1);
        let deny = (Decision::DenyVelocityLimitExceeded, 1);
        assert!((first, second) == (allow, deny) || (first, second) == (deny, allow));
    }

    #[test]
    fn demo_class_a_reveal_requires_jit_and_compliance_role() {
        let limiter = VelocityLimiter::new(1);
        for (role, without_jit, with_jit) in [
            (
                AppRole::Operator,
                Decision::DenyInsufficientRole,
                Decision::DenyInsufficientRole,
            ),
            (
                AppRole::BranchManager,
                Decision::DenyInsufficientRole,
                Decision::DenyInsufficientRole,
            ),
            (
                AppRole::SecurityAdmin,
                Decision::DenyInsufficientRole,
                Decision::DenyInsufficientRole,
            ),
            (
                AppRole::FabricAnalyticsReader,
                Decision::DenyFabricPiiProhibited,
                Decision::DenyFabricPiiProhibited,
            ),
            (
                AppRole::ComplianceOfficer,
                Decision::DenyMissingJitTicket,
                Decision::Allow,
            ),
        ] {
            for (has_jit_ticket, expected) in [(false, without_jit), (true, with_jit)] {
                let context = AccessContext {
                    role,
                    pii_class: PiiClass::ClassA,
                    has_jit_ticket,
                    ..operator_contact_context()
                };
                assert_eq!(
                    limiter.evaluate_reveal("tenant", "operator", context),
                    (expected, 0),
                    "{role:?}, JIT={has_jit_ticket}"
                );
            }
        }
    }

    #[test]
    fn demo_contact_budget_is_enforced_without_jit_but_does_not_limit_class_c() {
        let limiter = VelocityLimiter::new(1);
        let context = AccessContext {
            role: AppRole::ComplianceOfficer,
            ..operator_contact_context()
        };
        assert_eq!(
            limiter.evaluate_reveal("tenant", "officer", context),
            (Decision::Allow, 1)
        );
        assert_eq!(
            limiter.evaluate_reveal("tenant", "officer", context),
            (Decision::DenyVelocityLimitExceeded, 1)
        );
        assert_eq!(
            limiter.evaluate_reveal(
                "tenant",
                "officer",
                AccessContext {
                    pii_class: PiiClass::ClassC,
                    ..context
                }
            ),
            (Decision::Allow, 1)
        );
    }

    mod proptests {
        use super::*;
        use proptest::prelude::*;

        fn arb_isolation_mode() -> impl Strategy<Value = IsolationMode> {
            prop_oneof![
                Just(IsolationMode::SharedPoolRls),
                Just(IsolationMode::DeploymentStamp),
            ]
        }

        fn arb_role() -> impl Strategy<Value = AppRole> {
            prop_oneof![
                Just(AppRole::Operator),
                Just(AppRole::BranchManager),
                Just(AppRole::ComplianceOfficer),
                Just(AppRole::SecurityAdmin),
                Just(AppRole::FabricAnalyticsReader),
            ]
        }

        fn arb_pii_class() -> impl Strategy<Value = PiiClass> {
            prop_oneof![
                Just(PiiClass::ClassA),
                Just(PiiClass::ClassB),
                Just(PiiClass::ClassC),
            ]
        }

        proptest! {
            #[test]
            fn prop_tenancy_and_pii_lean_theorems_hold_for_all_inputs(
                mode in arb_isolation_mode(),
                principal_tenant in 0u32..10_000,
                same_tenant in any::<bool>(),
                principal_stamp in 0u32..500,
                same_stamp in any::<bool>(),
                role in arb_role(),
                consent in any::<bool>(),
                jit in any::<bool>(),
                velocity_tokens in prop_oneof![Just(0u32), 1u32..1_000],
                reveals_in_15m in 0u32..100,
                velocity_cap in 1u32..50,
                pii_class in arb_pii_class(),
            ) {
                let resource_tenant = principal_tenant + u32::from(!same_tenant);
                let resource_stamp = principal_stamp + u32::from(!same_stamp);
                let lean_ctx = LeanPrincipalContext {
                    tenant_id: principal_tenant,
                    stamp_id: principal_stamp,
                    role,
                    has_candidate_consent: consent,
                    has_valid_jit_ticket: jit,
                    remaining_velocity_tokens: velocity_tokens,
                };
                let lean_res = LeanStaffResource {
                    resource_tenant_id: resource_tenant,
                    resource_stamp_id: resource_stamp,
                    staff_id: 1,
                };

                // Theorem 1: cross_tenant_zero_leakage
                if principal_tenant != resource_tenant {
                    prop_assert!(!check_tenant_isolation_lean(mode, &lean_ctx, &lean_res));
                    prop_assert!(!can_reveal_pii_lean(mode, &lean_ctx, &lean_res));
                }

                // Theorem 1b: cross_stamp_zero_leakage
                if mode == IsolationMode::DeploymentStamp && principal_stamp != resource_stamp {
                    prop_assert!(!check_tenant_isolation_lean(mode, &lean_ctx, &lean_res));
                    prop_assert!(!can_reveal_pii_lean(mode, &lean_ctx, &lean_res));
                }

                // Theorem 2: pii_reveal_authorized
                if can_reveal_pii_lean(mode, &lean_ctx, &lean_res) {
                    prop_assert_eq!(principal_tenant, resource_tenant);
                    prop_assert!(velocity_tokens > 0);
                    prop_assert!(is_role_authorized_for_pii_lean(&lean_ctx));
                }

                // Theorem 2b: security_admin_cannot_reveal_pii & viewer_cannot_reveal_pii
                if matches!(role, AppRole::SecurityAdmin | AppRole::FabricAnalyticsReader) {
                    prop_assert!(!can_reveal_pii_lean(mode, &lean_ctx, &lean_res));
                }

                // Theorem 2c: zero_velocity_tokens_blocks_pii
                if velocity_tokens == 0 {
                    prop_assert!(!can_reveal_pii_lean(mode, &lean_ctx, &lean_res));
                }

                // Demo AccessContext consistency
                let access_ctx = AccessContext {
                    caller_tenant: principal_tenant,
                    target_tenant: resource_tenant,
                    isolation_mode: mode,
                    caller_stamp: principal_stamp,
                    target_stamp: resource_stamp,
                    role,
                    pii_class,
                    has_jit_ticket: jit,
                    reveals_in_15m,
                    velocity_cap,
                };
                if mode == IsolationMode::SharedPoolRls {
                    prop_assert_eq!(can_access_resource(&access_ctx), same_tenant);
                    prop_assert_eq!(check_tenant_isolation_lean(mode, &lean_ctx, &lean_res), same_tenant);
                    let matching_stamp = LeanPrincipalContext { stamp_id: resource_stamp, ..lean_ctx };
                    prop_assert_eq!(
                        can_reveal_pii_lean(mode, &lean_ctx, &lean_res),
                        can_reveal_pii_lean(mode, &matching_stamp, &lean_res)
                    );
                }
                let decision = evaluate_pii_access(&access_ctx);
                if principal_tenant != resource_tenant {
                    prop_assert_eq!(decision, Decision::DenyCrossTenant);
                } else if mode == IsolationMode::DeploymentStamp && principal_stamp != resource_stamp {
                    prop_assert_eq!(decision, Decision::DenyStampMismatch);
                } else if role == AppRole::FabricAnalyticsReader && pii_class != PiiClass::ClassC {
                    prop_assert_eq!(decision, Decision::DenyFabricPiiProhibited);
                }
            }
        }
    }
}
