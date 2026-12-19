namespace StaffMatchingSpec

/-- Tenant Isolation Mode: Shared Pool with FORCE RLS vs Dedicated Deployment Stamp -/
inductive IsolationMode where
  | SharedPoolRls
  | DeploymentStamp
  deriving DecidableEq, Repr

/-- 5-Tier Intra-Tenant Role Hierarchy -/
inductive TenantRole where
  | Operator
  | BranchManager
  | ComplianceOfficer
  | SecurityAdmin
  | Viewer
  deriving DecidableEq, Repr

/-- Security Context of a Requesting Principal -/
structure PrincipalContext where
  tenantId : Nat
  stampId : Nat
  role : TenantRole
  hasCandidateConsent : Bool
  hasValidJitTicket : Bool
  remainingVelocityTokens : Nat
  deriving DecidableEq, Repr

/-- Target Staff Resource Metadata -/
structure StaffResource where
  resourceTenantId : Nat
  resourceStampId : Nat
  staffId : Nat
  deriving DecidableEq, Repr

/-- Tenant Isolation Access Decision (INV-TENANT-01) -/
def checkTenantIsolation (mode : IsolationMode) (ctx : PrincipalContext) (res : StaffResource) : Bool :=
  match mode with
  | IsolationMode.SharedPoolRls => decide (ctx.tenantId = res.resourceTenantId)
  | IsolationMode.DeploymentStamp =>
      decide (ctx.tenantId = res.resourceTenantId) && decide (ctx.stampId = res.resourceStampId)

/-- Role-based + JIT/Consent Authorization for Unmasked PII Reveal (INV-PII-02) -/
def isRoleAuthorizedForPii (ctx : PrincipalContext) : Bool :=
  match ctx.role with
  | TenantRole.Operator => ctx.hasCandidateConsent
  | TenantRole.BranchManager => ctx.hasValidJitTicket
  | TenantRole.ComplianceOfficer => ctx.hasValidJitTicket
  | TenantRole.SecurityAdmin => false
  | TenantRole.Viewer => false

/-- Complete PII Reveal Guard combining Tenant Isolation, Velocity Token Bucket, and Role/JIT check -/
def canRevealPii (mode : IsolationMode) (ctx : PrincipalContext) (res : StaffResource) : Bool :=
  checkTenantIsolation mode ctx res &&
  decide (ctx.remainingVelocityTokens > 0) &&
  isRoleAuthorizedForPii ctx

/-- Quota remaining in the short window after an otherwise authorized reveal. -/
def piiRevealQuotaAfter (used15m used24h : Nat) : Option Nat :=
  if used15m < 15 ∧ used24h < 60 then some (14 - used15m) else none

theorem pii_quota_allows_iff (used15m used24h : Nat) :
    (piiRevealQuotaAfter used15m used24h).isSome = true ↔ used15m < 15 ∧ used24h < 60 := by
  by_cases h : used15m < 15 ∧ used24h < 60 <;> simp [piiRevealQuotaAfter, h]

/-- Theorem 1 (INV-TENANT-01): Cross-Tenant Zero Leakage across both SharedPoolRls and DeploymentStamp -/
theorem cross_tenant_zero_leakage
    (mode : IsolationMode)
    (ctx : PrincipalContext)
    (res : StaffResource)
    (h_diff : ctx.tenantId ≠ res.resourceTenantId) :
    checkTenantIsolation mode ctx res = false := by
  cases mode with
  | SharedPoolRls =>
    simp [checkTenantIsolation, h_diff]
  | DeploymentStamp =>
    simp [checkTenantIsolation, h_diff]

/-- Theorem 1b: Deployment Stamp mismatch also guarantees zero access even if tenantId were spoofed -/
theorem cross_stamp_zero_leakage
    (ctx : PrincipalContext)
    (res : StaffResource)
    (h_stamp : ctx.stampId ≠ res.resourceStampId) :
    checkTenantIsolation IsolationMode.DeploymentStamp ctx res = false := by
  simp [checkTenantIsolation, h_stamp]

/-- Theorem 2 (INV-PII-02): Unmasked PII Reveal implies same tenant, positive velocity tokens, and authorized role -/
theorem pii_reveal_authorized
    (mode : IsolationMode)
    (ctx : PrincipalContext)
    (res : StaffResource)
    (h_ok : canRevealPii mode ctx res = true) :
    ctx.tenantId = res.resourceTenantId ∧
    ctx.remainingVelocityTokens > 0 ∧
    isRoleAuthorizedForPii ctx = true := by
  unfold canRevealPii at h_ok
  revert h_ok
  cases h_iso : checkTenantIsolation mode ctx res <;> simp
  intro h_vel h_role
  refine ⟨?_, h_vel, h_role⟩
  cases mode with
  | SharedPoolRls =>
    simp [checkTenantIsolation] at h_iso
    exact h_iso
  | DeploymentStamp =>
    simp [checkTenantIsolation] at h_iso
    exact h_iso.1

/-- Theorem 2b: SecurityAdmin and Viewer can never reveal raw PII under any circumstance -/
theorem security_admin_cannot_reveal_pii
    (mode : IsolationMode)
    (ctx : PrincipalContext)
    (res : StaffResource)
    (h_role : ctx.role = TenantRole.SecurityAdmin) :
    canRevealPii mode ctx res = false := by
  unfold canRevealPii isRoleAuthorizedForPii
  rw [h_role]
  simp

theorem viewer_cannot_reveal_pii
    (mode : IsolationMode)
    (ctx : PrincipalContext)
    (res : StaffResource)
    (h_role : ctx.role = TenantRole.Viewer) :
    canRevealPii mode ctx res = false := by
  unfold canRevealPii isRoleAuthorizedForPii
  rw [h_role]
  simp

/-- Theorem 2c: Exhausted velocity token bucket (0 remaining tokens) blocks PII reveal (anti-bulk-exfiltration) -/
theorem zero_velocity_tokens_blocks_pii
    (mode : IsolationMode)
    (ctx : PrincipalContext)
    (res : StaffResource)
    (h_zero : ctx.remainingVelocityTokens = 0) :
    canRevealPii mode ctx res = false := by
  unfold canRevealPii
  rw [h_zero]
  simp

end StaffMatchingSpec
