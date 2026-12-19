use super::*;
use std::{collections::HashSet, fs};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Oracle {
    schema_version: u32,
    genesis: String,
    case_count: usize,
    append_steps: Vec<AppendStep>,
    verification_cases: Vec<VerificationCase>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AppendStep {
    source: usize,
    tenant: String,
    sequence: u64,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    previous_source: Option<usize>,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    previous_hash_source: Option<usize>,
    snapshots: Vec<Snapshot>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Snapshot {
    tenant: String,
    sources: Vec<usize>,
    verified: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct VerificationCase {
    tenant: String,
    label: String,
    records: Vec<Record>,
    verified: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    source: usize,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    edit: Option<Edit>,
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Edit {
    Tenant {
        tenant: String,
    },
    Sequence {
        sequence: u64,
    },
    Predecessor {
        #[serde(deserialize_with = "Deserialize::deserialize")]
        source: Option<usize>,
    },
    StalePayload,
    BadDigest,
}

fn reference_hash<'a>(
    genesis: &'a str,
    appended: &'a [AuditChainRecord],
    source: Option<usize>,
) -> &'a str {
    source.map_or(genesis, |source| appended[source].current_hash.as_str())
}

impl Record {
    fn materialize(&self, appended: &[AuditChainRecord], genesis: &str) -> AuditChainRecord {
        let mut row = appended[self.source].clone();
        match &self.edit {
            None => return row,
            Some(Edit::Tenant { tenant }) => row.tenant_id.clone_from(tenant),
            Some(Edit::Sequence { sequence }) => row.seq = *sequence,
            Some(Edit::Predecessor { source }) => {
                row.prev_hash = reference_hash(genesis, appended, *source).to_owned();
            }
            Some(Edit::StalePayload) => {
                row.reveal_count_15m += 1;
                return row;
            }
            Some(Edit::BadDigest) => {
                let other_digit = if row.current_hash.starts_with('a') {
                    "b"
                } else {
                    "a"
                };
                row.current_hash.replace_range(..1, other_digit);
                return row;
            }
        }
        // Isolate structural faults from digest mismatch.
        row.current_hash = row.compute_hash();
        row
    }
}

#[test]
#[ignore = "requires STAFFMATCH_AUDIT_CHAIN_ORACLE_PATH pointing to generated Lean JSON"]
fn lean4_audit_chain_matches_demo_ledger() {
    let path = std::env::var_os("STAFFMATCH_AUDIT_CHAIN_ORACLE_PATH")
        .expect("set STAFFMATCH_AUDIT_CHAIN_ORACLE_PATH to the generated Lean audit oracle");
    let oracle: Oracle =
        serde_json::from_slice(&fs::read(path).expect("read generated Lean audit oracle"))
            .expect("valid typed Lean audit oracle");
    assert_eq!(oracle.schema_version, 2);
    assert_eq!(oracle.case_count, 70);
    assert_eq!(
        oracle.case_count,
        oracle.append_steps.len() + oracle.verification_cases.len()
    );

    let ledger = AuditLedger::new();
    let mut appended = Vec::new();
    let decisions = [
        Decision::Allow,
        Decision::DenyVelocityLimitExceeded,
        Decision::DenyMissingJitTicket,
        Decision::Allow,
        Decision::Allow,
        Decision::DenyInsufficientRole,
    ];
    assert_eq!(oracle.append_steps.len(), decisions.len());
    for (source, step) in oracle.append_steps.iter().enumerate() {
        assert_eq!(step.source, source);
        let record = ledger.append(
            &step.tenant,
            "synthetic-operator",
            AppRole::Operator,
            &format!("synthetic-staff-{source}"),
            PiiClass::ClassB,
            None,
            decisions[source],
            u32::try_from(source).unwrap(),
        );
        assert_eq!(record.tenant_id, step.tenant, "append {source}");
        assert_eq!(record.seq, step.sequence, "append {source}");
        assert_eq!(step.previous_hash_source, step.previous_source);
        assert_eq!(
            record.prev_hash,
            reference_hash(&oracle.genesis, &appended, step.previous_hash_source),
            "append {source}"
        );
        assert!(
            record.current_hash.len() == 64
                && record
                    .current_hash
                    .bytes()
                    .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f')),
            "append {source}: expected 64 lower-case hex digits"
        );
        appended.push(record);
        assert_eq!(step.snapshots.len(), 4);
        let mut scopes = HashSet::new();
        for snapshot in &step.snapshots {
            assert!(scopes.insert(snapshot.tenant.as_str()), "append {source}");
            let (actual, verified) = ledger.tenant_snapshot(&snapshot.tenant);
            assert_eq!(verified, snapshot.verified, "append {source}");
            assert_eq!(
                actual
                    .iter()
                    .map(|row| &row.current_hash)
                    .collect::<Vec<_>>(),
                snapshot
                    .sources
                    .iter()
                    .map(|&index| &appended[index].current_hash)
                    .collect::<Vec<_>>(),
                "append {source}: snapshot for {}",
                snapshot.tenant
            );
        }
        assert!(ledger.verify_integrity());
    }

    let mut labels = HashSet::new();
    let mut accepted = 0;
    for case in &oracle.verification_cases {
        assert!(labels.insert((&case.tenant, &case.label)), "duplicate case");
        let records: Vec<_> = case
            .records
            .iter()
            .map(|row| row.materialize(&appended, &oracle.genesis))
            .collect();
        assert_eq!(
            AuditLedger::verify_chain(&case.tenant, &records),
            case.verified,
            "{}: {}",
            case.tenant,
            case.label
        );
        accepted += usize::from(case.verified);
    }
    assert_eq!(accepted, 10, "intact snapshots and valid prefixes");
    println!(
        "Verified {} appends and {} snapshot checks against Lean ({} accepted)",
        appended.len(),
        oracle.verification_cases.len(),
        accepted
    );
}
