use axum::{
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use staff_matching_domain::AppRole;

pub const DEFAULT_DEMO_TENANT_ID: &str = "11111111-1111-1111-1111-111111111111";
pub const DEFAULT_DEMO_STAMP_ID: &str = "stamp-jpe-01";
pub const DEFAULT_DEMO_OPERATOR_ID: &str = "op-a";
pub const DEFAULT_DEV_AUTH_SECRET: &str = "staffmatch-horizon-dev-hmac-secret-2026";

/// Explicit runtime execution mode.
/// - `Production`: Requires cryptographic Bearer token (`Authorization: Bearer <token>`),
///   rejects unauthenticated `X-Tenant-Id` / `X-Operator-Role` header spoofing with `401`,
///   and fails readiness checks (`503`) if HorizonDB is unreachable.
/// - `Demo`: Serves interactive Web Portal / PoC demo state while still enforcing
///   cross-tenant parameter consistency, role validation, and signed token verification
///   whenever a Bearer token is supplied.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ExecutionMode {
    Production,
    Demo,
}

impl ExecutionMode {
    pub fn from_env() -> Result<Self, String> {
        let value = match std::env::var("STAFFMATCH_EXECUTION_MODE") {
            Ok(value) => value,
            Err(std::env::VarError::NotPresent) => return Ok(Self::Production),
            Err(err) => return Err(format!("Invalid STAFFMATCH_EXECUTION_MODE: {err}")),
        };
        match value.trim().to_ascii_lowercase().as_str() {
            "prod" | "production" | "strict" => Ok(Self::Production),
            "demo" => Ok(Self::Demo),
            _ => Err("STAFFMATCH_EXECUTION_MODE must be production or demo".into()),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Production => "production",
            Self::Demo => "demo",
        }
    }

    pub fn is_demo(self) -> bool {
        self == Self::Demo
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthSource {
    SignedBearerToken,
    DemoHeaderContext,
}

/// Verified caller identity bound at the BFF request boundary (`INV-AUTH-07`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthenticatedPrincipal {
    pub principal_id: String,
    pub tenant_id: String,
    pub stamp_id: String,
    pub placement_generation: Option<i64>,
    pub role: AppRole,
    pub auth_source: AuthSource,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum AuthError {
    MissingBearerToken,
    MalformedBearerToken,
    InvalidSignature,
    ExpiredToken,
    InvalidRoleClaim(String),
    InsufficientRole,
    CrossTenantSpoofingAttempt {
        principal_tenant: String,
        requested_tenant: String,
    },
    RoleElevationAttempt {
        principal_role: String,
        requested_role: String,
    },
}

impl AuthError {
    pub fn status_code(&self) -> StatusCode {
        match self {
            Self::MissingBearerToken
            | Self::MalformedBearerToken
            | Self::InvalidSignature
            | Self::ExpiredToken => StatusCode::UNAUTHORIZED,
            Self::InvalidRoleClaim(_)
            | Self::InsufficientRole
            | Self::CrossTenantSpoofingAttempt { .. }
            | Self::RoleElevationAttempt { .. } => StatusCode::FORBIDDEN,
        }
    }

    pub fn code_str(&self) -> &'static str {
        match self {
            Self::MissingBearerToken => "AUTH_MISSING_BEARER_TOKEN",
            Self::MalformedBearerToken => "AUTH_MALFORMED_BEARER_TOKEN",
            Self::InvalidSignature => "AUTH_INVALID_SIGNATURE",
            Self::ExpiredToken => "AUTH_EXPIRED_TOKEN",
            Self::InvalidRoleClaim(_) => "AUTH_INVALID_ROLE_CLAIM",
            Self::InsufficientRole => "AUTH_INSUFFICIENT_ROLE",
            Self::CrossTenantSpoofingAttempt { .. } => "AUTH_CROSS_TENANT_SPOOFING_DENIED",
            Self::RoleElevationAttempt { .. } => "AUTH_ROLE_ELEVATION_DENIED",
        }
    }
}

impl IntoResponse for AuthError {
    fn into_response(self) -> Response {
        let status = self.status_code();
        let body = serde_json::json!({
            "error": self.code_str(),
            "detail": format!("{:?}", self),
            "invariant": "INV-AUTH-07 (Authenticated Principal Binding & Cross-Tenant Spoofing Prevention)"
        });
        (status, Json(body)).into_response()
    }
}

fn compute_hmac_sha256_hex(secret: &str, message: &str) -> String {
    let mut block_key = [0u8; 64];
    let secret_bytes = secret.as_bytes();
    if secret_bytes.len() > 64 {
        let hashed = Sha256::digest(secret_bytes);
        block_key[..32].copy_from_slice(&hashed);
    } else {
        block_key[..secret_bytes.len()].copy_from_slice(secret_bytes);
    }

    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= block_key[i];
        opad[i] ^= block_key[i];
    }

    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(message.as_bytes());
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_hash);
    hex::encode(outer.finalize())
}

fn constant_time_eq_hex(a: &str, b: &str) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.bytes().zip(b.bytes()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Issues a compatibility token, valid only for placement generation 1:
/// `v1|<principal_id>|<tenant_id>|<stamp_id>|<role>|<exp_epoch_secs>|<hmac_hex>`
pub fn issue_signed_principal_token(
    secret: &str,
    principal_id: &str,
    tenant_id: &str,
    stamp_id: &str,
    role: AppRole,
    exp_epoch_secs: u64,
) -> String {
    let payload = format!(
        "v1|{}|{}|{}|{}|{}",
        principal_id,
        tenant_id,
        stamp_id,
        role.to_lean_str(),
        exp_epoch_secs
    );
    let sig = compute_hmac_sha256_hex(secret, &payload);
    format!("{}|{}", payload, sig)
}

/// Issues a generation-bound token for a trusted routing authority's placement.
/// `v2|<principal_id>|<tenant_id>|<stamp_id>|<role>|<exp_epoch_secs>|<generation>|<hmac_hex>`
pub fn issue_signed_placement_token(
    secret: &str,
    principal_id: &str,
    tenant_id: &str,
    stamp_id: &str,
    role: AppRole,
    exp_epoch_secs: u64,
    placement_generation: i64,
) -> Result<String, AuthError> {
    if placement_generation < 1 {
        return Err(AuthError::MalformedBearerToken);
    }
    let payload = format!(
        "v2|{principal_id}|{tenant_id}|{stamp_id}|{}|{exp_epoch_secs}|{placement_generation}",
        role.to_lean_str()
    );
    let sig = compute_hmac_sha256_hex(secret, &payload);
    Ok(format!("{payload}|{sig}"))
}

/// Verifies a compact HMAC-SHA256 signed principal token and extracts `AuthenticatedPrincipal`.
pub fn verify_signed_principal_token(
    secret: &str,
    token: &str,
    now_epoch_secs: u64,
) -> Result<AuthenticatedPrincipal, AuthError> {
    let parts: Vec<&str> = token.trim().split('|').collect();
    let (placement_generation, provided_sig) = match parts.as_slice() {
        ["v1", _, _, _, _, _, sig] => (1, sig.trim()),
        ["v2", _, _, _, _, _, raw, sig] => {
            let generation = raw
                .parse::<i64>()
                .ok()
                .filter(|generation| *generation > 0 && generation.to_string() == *raw)
                .ok_or(AuthError::MalformedBearerToken)?;
            (generation, sig.trim())
        }
        _ => return Err(AuthError::MalformedBearerToken),
    };
    let principal_id = parts[1].trim();
    let tenant_id = parts[2].trim();
    let stamp_id = parts[3].trim();
    let role_str = parts[4].trim();
    let exp_secs: u64 = parts[5]
        .trim()
        .parse()
        .map_err(|_| AuthError::MalformedBearerToken)?;
    if principal_id.is_empty() || tenant_id.is_empty() || stamp_id.is_empty() {
        return Err(AuthError::MalformedBearerToken);
    }

    let payload = format!(
        "{}|{principal_id}|{tenant_id}|{stamp_id}|{role_str}|{exp_secs}",
        parts[0]
    );
    let payload = if parts[0] == "v2" {
        format!("{payload}|{placement_generation}")
    } else {
        payload
    };
    let expected_sig = compute_hmac_sha256_hex(secret, &payload);
    if !constant_time_eq_hex(&expected_sig, provided_sig) {
        return Err(AuthError::InvalidSignature);
    }

    if now_epoch_secs > exp_secs {
        return Err(AuthError::ExpiredToken);
    }

    let role = AppRole::from_lean_str(role_str)
        .ok_or_else(|| AuthError::InvalidRoleClaim(role_str.to_string()))?;

    Ok(AuthenticatedPrincipal {
        principal_id: principal_id.to_string(),
        tenant_id: tenant_id.to_string(),
        stamp_id: stamp_id.to_string(),
        placement_generation: Some(placement_generation),
        role,
        auth_source: AuthSource::SignedBearerToken,
    })
}

fn resolve_effective_mode(headers: &HeaderMap, state_mode: ExecutionMode) -> ExecutionMode {
    if state_mode == ExecutionMode::Production {
        return ExecutionMode::Production;
    }
    if let Some(hdr) = headers
        .get("x-execution-mode")
        .and_then(|v| v.to_str().ok())
    {
        if hdr.trim().eq_ignore_ascii_case("production")
            || hdr.trim().eq_ignore_ascii_case("strict")
        {
            return ExecutionMode::Production;
        }
    }
    ExecutionMode::Demo
}

/// Authenticates an incoming HTTP request and binds the caller's `AuthenticatedPrincipal`.
///
/// Security invariants enforced (`INV-AUTH-07`):
/// 1. If an `Authorization: Bearer <token>` header is present, its HMAC-SHA256 signature,
///    expiration, and role claim are strictly verified in both `Production` and `Demo` modes.
/// 2. If `X-Tenant-Id` or `explicit_tenant_param` conflicts with the verified principal's
///    `tenant_id`, the request is rejected with `403 Forbidden (CrossTenantSpoofingAttempt)`.
/// 3. If `X-Operator-Role` conflicts with the verified principal's `role`, the request is
///    rejected with `403 Forbidden (RoleElevationAttempt)`.
/// 4. In `ExecutionMode::Production`, requests without a valid `Authorization: Bearer <token>`
///    are rejected with `401 Unauthorized (MissingBearerToken)`.
/// 5. In `ExecutionMode::Demo`, header/query context is permitted for interactive UI testing,
///    but conflicting `X-Tenant-Id` vs `explicit_tenant_param` or invalid role names are still
///    rejected with `403 Forbidden`.
pub fn authenticate_request(
    headers: &HeaderMap,
    explicit_tenant_param: Option<&str>,
    state_mode: ExecutionMode,
    auth_secret: &str,
) -> Result<AuthenticatedPrincipal, AuthError> {
    let mode = resolve_effective_mode(headers, state_mode);

    let header_tenant = headers
        .get("x-tenant-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let param_tenant = explicit_tenant_param
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("all"));

    let header_role_raw = headers
        .get("x-operator-role")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if let Some(auth_hdr) = headers.get("authorization") {
        let auth_hdr = auth_hdr
            .to_str()
            .map_err(|_| AuthError::MalformedBearerToken)?;
        let token = auth_hdr
            .strip_prefix("Bearer ")
            .or_else(|| auth_hdr.strip_prefix("bearer "))
            .ok_or(AuthError::MalformedBearerToken)?;

        let now_secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);

        let principal = verify_signed_principal_token(auth_secret, token, now_secs)?;

        if let Some(ht) = header_tenant {
            if ht != principal.tenant_id {
                return Err(AuthError::CrossTenantSpoofingAttempt {
                    principal_tenant: principal.tenant_id,
                    requested_tenant: ht.to_string(),
                });
            }
        }
        if let Some(pt) = param_tenant {
            if pt != principal.tenant_id {
                return Err(AuthError::CrossTenantSpoofingAttempt {
                    principal_tenant: principal.tenant_id,
                    requested_tenant: pt.to_string(),
                });
            }
        }
        if let Some(hr) = header_role_raw {
            let parsed_hr = AppRole::from_lean_str(hr)
                .ok_or_else(|| AuthError::InvalidRoleClaim(hr.to_string()))?;
            if parsed_hr != principal.role {
                return Err(AuthError::RoleElevationAttempt {
                    principal_role: principal.role.to_lean_str().to_string(),
                    requested_role: hr.to_string(),
                });
            }
        }

        return Ok(principal);
    }

    if mode == ExecutionMode::Production {
        return Err(AuthError::MissingBearerToken);
    }

    // Demo mode validation: still forbid conflicting tenant headers vs query/body params
    if let (Some(ht), Some(pt)) = (header_tenant, param_tenant) {
        if ht != pt {
            return Err(AuthError::CrossTenantSpoofingAttempt {
                principal_tenant: ht.to_string(),
                requested_tenant: pt.to_string(),
            });
        }
    }

    let role = match header_role_raw {
        Some(r) => {
            AppRole::from_lean_str(r).ok_or_else(|| AuthError::InvalidRoleClaim(r.to_string()))?
        }
        None => AppRole::Operator,
    };

    let tenant_id = header_tenant
        .or(param_tenant)
        .unwrap_or(DEFAULT_DEMO_TENANT_ID)
        .to_string();

    let stamp_id = headers
        .get("x-stamp-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_DEMO_STAMP_ID)
        .to_string();

    let principal_id = headers
        .get("x-operator-id")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_DEMO_OPERATOR_ID)
        .to_string();

    Ok(AuthenticatedPrincipal {
        principal_id,
        tenant_id,
        stamp_id,
        placement_generation: None,
        role,
        auth_source: AuthSource::DemoHeaderContext,
    })
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;

    #[test]
    fn versioned_token_binds_a_positive_canonical_sql_generation() {
        let secret = "test-only stamp generation test signing secret";
        let issue = |generation| {
            issue_signed_placement_token(
                secret,
                "actor",
                "tenant",
                "shared",
                AppRole::Operator,
                5,
                generation,
            )
        };
        let token = issue(i64::MAX).unwrap();
        assert_eq!(
            verify_signed_principal_token(secret, &token, 5)
                .unwrap()
                .placement_generation,
            Some(i64::MAX),
        );
        let tampered = token.replace("|9223372036854775807|", "|2|");
        assert_eq!(
            verify_signed_principal_token(secret, &tampered, 5),
            Err(AuthError::InvalidSignature)
        );
        for generation in ["", "0", "-1", "02", "+2", " 2", "9223372036854775808"] {
            let payload = format!("v2|actor|tenant|shared|Operator|5|{generation}");
            let token = format!("{payload}|{}", compute_hmac_sha256_hex(secret, &payload));
            assert_eq!(
                verify_signed_principal_token(secret, &token, 5),
                Err(AuthError::MalformedBearerToken),
                "{generation:?}",
            );
        }
        assert!(issue(0).is_err());
        assert!(issue(-1).is_err());
    }

    #[test]
    fn lean4_production_signed_scope_matches() {
        #[derive(serde::Deserialize)]
        struct Case {
            signed: bool,
            header_matches: bool,
            query_matches: bool,
            role_matches: bool,
            allowed: bool,
        }
        #[derive(serde::Deserialize)]
        struct Oracle {
            auth: Vec<Case>,
        }
        let oracle: Oracle = serde_json::from_str(include_str!(
            "../../../contracts/lean-production-policy.json"
        ))
        .unwrap();
        let secret = "isolated-oracle-test-principal-signing-key";
        let token = issue_signed_principal_token(
            secret,
            "operator",
            "tenant-a",
            "shared",
            AppRole::Operator,
            u64::MAX,
        );
        let mut seen = std::collections::HashSet::new();
        for Case {
            signed,
            header_matches,
            query_matches,
            role_matches,
            allowed,
        } in oracle.auth
        {
            assert!(seen.insert((signed, header_matches, query_matches, role_matches)));
            let mut headers = HeaderMap::new();
            if signed {
                headers.insert("authorization", format!("Bearer {token}").parse().unwrap());
            }
            headers.insert(
                "x-tenant-id",
                if header_matches {
                    "tenant-a"
                } else {
                    "tenant-b"
                }
                .parse()
                .unwrap(),
            );
            headers.insert(
                "x-operator-role",
                if role_matches { "Operator" } else { "Viewer" }
                    .parse()
                    .unwrap(),
            );
            let query = if query_matches {
                "tenant-a"
            } else {
                "tenant-b"
            };
            assert_eq!(
                authenticate_request(&headers, Some(query), ExecutionMode::Production, secret)
                    .is_ok(),
                allowed,
                "signed={signed}, header={header_matches}, query={query_matches}, role={role_matches}"
            );
        }
        assert_eq!(seen.len(), 16);
    }

    #[test]
    fn lean4_token_claims_match_verifier() {
        #[derive(Debug, serde::Deserialize)]
        struct Case {
            shape: String,
            principal: String,
            tenant: String,
            stamp: String,
            raw_expiry: String,
            signed_expiry: u64,
            raw_role: String,
            valid_signature: bool,
            expected: String,
        }
        const ENV: &str = "STAFFMATCH_TOKEN_CLAIMS_ORACLE_PATH";
        let Some(oracle) = std::env::var_os(ENV) else {
            assert!(
                std::env::var_os("STAFFMATCH_REQUIRE_LEAN_ORACLES").is_none(),
                "required generated Lean oracle: set {ENV}"
            );
            return;
        };
        let cases: Vec<Case> = serde_json::from_slice(&std::fs::read(oracle).unwrap()).unwrap();
        let mut seen = std::collections::HashSet::new();
        let secret = "isolated-oracle-test-token-claim-key";
        for case in cases {
            let signature = if case.valid_signature {
                compute_hmac_sha256_hex(
                    secret,
                    &format!(
                        "v1|{}|{}|{}|{}|{}",
                        case.principal.trim(),
                        case.tenant.trim(),
                        case.stamp.trim(),
                        case.raw_role.trim(),
                        case.signed_expiry
                    ),
                )
            } else {
                "invalid".into()
            };
            let version = if case.shape == "wrong_version" {
                "v2"
            } else {
                "v1"
            };
            let canonical_fields = format!(
                "{version}|{}|{}|{}|{}|{}",
                case.principal, case.tenant, case.stamp, case.raw_role, case.raw_expiry
            );
            let token = match case.shape.as_str() {
                "v1" | "wrong_version" => format!("{canonical_fields}|{signature}"),
                "missing_field" => canonical_fields,
                "extra_field" => format!("{canonical_fields}|{signature}|extra"),
                shape => panic!("unexpected Lean token envelope {shape}"),
            };
            assert!(seen.insert(token.clone()), "{case:?}");
            match verify_signed_principal_token(secret, &token, 100) {
                Ok(principal) => {
                    assert_eq!(case.expected, "accepted", "{case:?}");
                    assert_eq!(principal.principal_id, case.principal.trim());
                    assert_eq!(principal.tenant_id, case.tenant.trim());
                    assert_eq!(principal.stamp_id, case.stamp.trim());
                    let role = match case.raw_role.trim() {
                        "Viewer" => "FabricAnalyticsReader",
                        other => other,
                    };
                    assert_eq!(principal.role.to_lean_str(), role);
                    assert_eq!(principal.auth_source, AuthSource::SignedBearerToken);
                }
                Err(error) => assert_eq!(error.code_str(), case.expected, "{case:?}"),
            }
        }
        assert_eq!(seen.len(), 2240);
    }

    use axum::http::HeaderValue;

    #[test]
    fn execution_mode_environment_defaults_to_production_and_validates_values() {
        use std::{ffi::OsStr, process::Command};

        const CHILD: &str = "STAFFMATCH_EXECUTION_MODE_TEST_CHILD";
        const MODE: &str = "STAFFMATCH_EXECUTION_MODE";
        if std::env::var_os(CHILD).is_some() {
            match ExecutionMode::from_env() {
                Ok(mode) => println!("selected mode: {mode:?}"),
                Err(err) => println!("configuration error: {err}"),
            }
            return;
        }

        // Isolate the environment from other tests running in parallel.
        let check = |value: Option<&OsStr>, expected: &str| {
            let mut child = Command::new(std::env::current_exe().unwrap());
            child
                .args([
                    "--exact",
                    "auth::tests::execution_mode_environment_defaults_to_production_and_validates_values",
                    "--nocapture",
                    "--format=terse",
                ])
                .env(CHILD, "1")
                .env_remove(MODE);
            if let Some(value) = value {
                child.env(MODE, value);
            }
            let output = child.output().unwrap();
            let stdout = String::from_utf8_lossy(&output.stdout);
            assert!(
                output.status.success() && stdout.lines().any(|line| line.starts_with(expected)),
                "{value:?}: expected {expected:?}, got {stdout}\n{}",
                String::from_utf8_lossy(&output.stderr)
            );
        };
        for (value, expected) in [
            (None, "selected mode: Production"),
            (Some("production"), "selected mode: Production"),
            (Some(" PrOd "), "selected mode: Production"),
            (Some("strict"), "selected mode: Production"),
            (Some(" DeMo "), "selected mode: Demo"),
            (
                Some(""),
                "configuration error: STAFFMATCH_EXECUTION_MODE must be production or demo",
            ),
            (
                Some("development"),
                "configuration error: STAFFMATCH_EXECUTION_MODE must be production or demo",
            ),
        ] {
            check(value.map(OsStr::new), expected);
        }
        #[cfg(unix)]
        {
            use std::os::unix::ffi::OsStrExt;
            check(
                Some(OsStr::from_bytes(b"\xff")),
                "configuration error: Invalid STAFFMATCH_EXECUTION_MODE:",
            );
        }
    }

    #[test]
    fn request_mode_can_require_bearer_but_cannot_enable_demo_auth_in_production() {
        let mut headers = HeaderMap::new();
        headers.insert("x-operator-id", HeaderValue::from_static("demo-actor"));
        headers.insert("x-tenant-id", HeaderValue::from_static("demo-tenant"));
        let authenticate = |mode, headers: &HeaderMap| {
            authenticate_request(headers, Some("demo-tenant"), mode, DEFAULT_DEV_AUTH_SECRET)
        };

        headers.insert("x-execution-mode", HeaderValue::from_static("demo"));
        let demo = authenticate(ExecutionMode::Demo, &headers).unwrap();
        assert_eq!(demo.auth_source, AuthSource::DemoHeaderContext);
        assert_eq!(demo.principal_id, "demo-actor");
        assert_eq!(demo.tenant_id, "demo-tenant");
        assert_eq!(
            authenticate(ExecutionMode::Production, &headers),
            Err(AuthError::MissingBearerToken)
        );

        for strict in ["  PrOdUcTiOn  ", "STRICT"] {
            headers.insert("x-execution-mode", HeaderValue::from_static(strict));
            assert_eq!(
                authenticate(ExecutionMode::Demo, &headers),
                Err(AuthError::MissingBearerToken),
                "{strict}"
            );
        }
    }

    #[test]
    fn bearer_binds_demo_identity_and_validates_context_headers() {
        let token = issue_signed_principal_token(
            DEFAULT_DEV_AUTH_SECRET,
            "signed-actor",
            "signed-tenant",
            "signed-stamp",
            AppRole::BranchManager,
            u64::MAX / 2,
        );
        let mut headers = HeaderMap::new();
        headers.insert(
            "authorization",
            HeaderValue::from_str(&format!("bearer {token}")).unwrap(),
        );
        headers.insert("x-tenant-id", HeaderValue::from_static(" signed-tenant "));
        headers.insert("x-operator-role", HeaderValue::from_static("BranchManager"));
        headers.insert("x-operator-id", HeaderValue::from_static("demo-actor"));
        headers.insert("x-stamp-id", HeaderValue::from_static("demo-stamp"));
        let authenticate = |headers: &HeaderMap| {
            authenticate_request(
                headers,
                Some(" All "),
                ExecutionMode::Demo,
                DEFAULT_DEV_AUTH_SECRET,
            )
        };
        assert_eq!(
            authenticate(&headers),
            Ok(AuthenticatedPrincipal {
                principal_id: "signed-actor".into(),
                tenant_id: "signed-tenant".into(),
                stamp_id: "signed-stamp".into(),
                placement_generation: Some(1),
                role: AppRole::BranchManager,
                auth_source: AuthSource::SignedBearerToken,
            })
        );

        headers.insert("x-tenant-id", HeaderValue::from_static("other-tenant"));
        assert_eq!(
            authenticate(&headers),
            Err(AuthError::CrossTenantSpoofingAttempt {
                principal_tenant: "signed-tenant".into(),
                requested_tenant: "other-tenant".into(),
            })
        );
        headers.remove("x-tenant-id");
        headers.insert("x-operator-role", HeaderValue::from_static("UnknownRole"));
        assert_eq!(
            authenticate(&headers),
            Err(AuthError::InvalidRoleClaim("UnknownRole".into()))
        );
    }

    #[test]
    fn invalid_credentials_do_not_fall_back_to_demo_headers() {
        let secret = "test-only signing key long enough to exercise HMAC with a key above the SHA-256 block size";
        let header = |credentials: &str| HeaderValue::from_str(credentials).unwrap();
        let signed = |payload: &str| {
            header(&format!(
                "Bearer {payload}|{}",
                compute_hmac_sha256_hex(secret, payload)
            ))
        };
        let unauthorized = StatusCode::UNAUTHORIZED;
        let malformed = "AUTH_MALFORMED_BEARER_TOKEN";
        let mut headers = HeaderMap::new();
        headers.insert("x-tenant-id", HeaderValue::from_static("demo-tenant"));
        for (credentials, status, code) in [
            (header("Basic placeholder"), unauthorized, malformed),
            (header("Bearer incomplete"), unauthorized, malformed),
            (
                signed("v2|actor|demo-tenant|stamp|Operator|4102444800"),
                unauthorized,
                malformed,
            ),
            (
                signed("v1|actor|demo-tenant|stamp|Operator|invalid"),
                unauthorized,
                malformed,
            ),
            (
                signed("v1|actor|demo-tenant||Operator|4102444800"),
                unauthorized,
                malformed,
            ),
            (
                header("Bearer v1|actor|demo-tenant|stamp|Operator|4102444800|00"),
                unauthorized,
                "AUTH_INVALID_SIGNATURE",
            ),
            (
                signed("v1|actor|demo-tenant|stamp|Operator|1"),
                unauthorized,
                "AUTH_EXPIRED_TOKEN",
            ),
            (
                signed("v1|actor|demo-tenant|stamp|UnknownRole|4102444800"),
                StatusCode::FORBIDDEN,
                "AUTH_INVALID_ROLE_CLAIM",
            ),
            (
                HeaderValue::from_bytes(b"\xff").unwrap(),
                unauthorized,
                malformed,
            ),
        ] {
            headers.insert("authorization", credentials);
            let err =
                authenticate_request(&headers, None, ExecutionMode::Demo, secret).unwrap_err();
            assert_eq!(err.code_str(), code);
            assert_eq!(err.status_code(), status);
        }
    }

    #[test]
    fn production_mode_rejects_unauthenticated_header_spoofing() {
        let mut headers = HeaderMap::new();
        headers.insert(
            "x-tenant-id",
            HeaderValue::from_static("22222222-2222-2222-2222-222222222222"),
        );
        headers.insert(
            "x-operator-role",
            HeaderValue::from_static("ComplianceOfficer"),
        );

        let res = authenticate_request(
            &headers,
            None,
            ExecutionMode::Production,
            DEFAULT_DEV_AUTH_SECRET,
        );
        assert_eq!(res, Err(AuthError::MissingBearerToken));
        assert_eq!(res.unwrap_err().status_code(), StatusCode::UNAUTHORIZED);
    }

    #[test]
    fn signed_bearer_token_roundtrips_and_blocks_cross_tenant_or_role_tampering() {
        let token = issue_signed_principal_token(
            DEFAULT_DEV_AUTH_SECRET,
            "op-a",
            "11111111-1111-1111-1111-111111111111",
            "stamp-jpe-01",
            AppRole::Operator,
            4_102_444_800, // 2100-01-01
        );

        let mut headers = HeaderMap::new();
        headers.insert(
            "authorization",
            HeaderValue::from_str(&format!("Bearer {}", token)).unwrap(),
        );

        // Valid authenticated request in Production mode succeeds
        let principal = authenticate_request(
            &headers,
            Some("11111111-1111-1111-1111-111111111111"),
            ExecutionMode::Production,
            DEFAULT_DEV_AUTH_SECRET,
        )
        .expect("valid token must authenticate");
        assert_eq!(principal.tenant_id, "11111111-1111-1111-1111-111111111111");
        assert_eq!(principal.role, AppRole::Operator);
        assert_eq!(principal.auth_source, AuthSource::SignedBearerToken);

        // Cross-tenant query/body parameter tampering is rejected with 403
        let cross_tenant = authenticate_request(
            &headers,
            Some("22222222-2222-2222-2222-222222222222"),
            ExecutionMode::Production,
            DEFAULT_DEV_AUTH_SECRET,
        );
        assert!(matches!(
            cross_tenant,
            Err(AuthError::CrossTenantSpoofingAttempt { .. })
        ));
        assert_eq!(
            cross_tenant.unwrap_err().status_code(),
            StatusCode::FORBIDDEN
        );

        // Role elevation via X-Operator-Role header against Operator token is rejected with 403
        headers.insert(
            "x-operator-role",
            HeaderValue::from_static("ComplianceOfficer"),
        );
        let role_elevation = authenticate_request(
            &headers,
            None,
            ExecutionMode::Production,
            DEFAULT_DEV_AUTH_SECRET,
        );
        assert!(matches!(
            role_elevation,
            Err(AuthError::RoleElevationAttempt { .. })
        ));
    }

    #[test]
    fn forged_signature_and_expired_token_are_rejected() {
        let valid_token = issue_signed_principal_token(
            DEFAULT_DEV_AUTH_SECRET,
            "op-a",
            "11111111-1111-1111-1111-111111111111",
            "stamp-jpe-01",
            AppRole::BranchManager,
            2_000_000_000,
        );

        // Tamper tenant ID in token payload while keeping old signature
        let tampered = valid_token.replace(
            "11111111-1111-1111-1111-111111111111",
            "22222222-2222-2222-2222-222222222222",
        );
        assert_eq!(
            verify_signed_principal_token(DEFAULT_DEV_AUTH_SECRET, &tampered, 1_900_000_000),
            Err(AuthError::InvalidSignature)
        );

        // Expired token check
        assert_eq!(
            verify_signed_principal_token(DEFAULT_DEV_AUTH_SECRET, &valid_token, 2_000_000_001),
            Err(AuthError::ExpiredToken)
        );
    }

    #[test]
    fn demo_mode_rejects_conflicting_header_and_query_tenant_or_unknown_role() {
        let mut headers = HeaderMap::new();
        headers.insert(
            "x-tenant-id",
            HeaderValue::from_static("11111111-1111-1111-1111-111111111111"),
        );

        let mismatch = authenticate_request(
            &headers,
            Some("22222222-2222-2222-2222-222222222222"),
            ExecutionMode::Demo,
            DEFAULT_DEV_AUTH_SECRET,
        );
        assert!(matches!(
            mismatch,
            Err(AuthError::CrossTenantSpoofingAttempt { .. })
        ));

        headers.insert("x-operator-role", HeaderValue::from_static("SuperRootGod"));
        let bad_role =
            authenticate_request(&headers, None, ExecutionMode::Demo, DEFAULT_DEV_AUTH_SECRET);
        assert_eq!(
            bad_role,
            Err(AuthError::InvalidRoleClaim("SuperRootGod".to_string()))
        );
    }
}
