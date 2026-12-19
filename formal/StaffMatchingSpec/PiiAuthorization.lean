namespace StaffMatchingSpec.PiiAuthorization

inductive MembershipRole where
  | operator | branchManager | finance
  deriving DecidableEq

structure Request where
  tenantId : Option Nat
  actorId : Option Nat
  roleClaim : String
  branchId : Option Nat
  staffId : Option Nat
  proposalId : Option Nat
  purposeCode : Option String
  jitApprovalId : Option Nat

structure Membership where
  tenantId : Nat
  userId : Nat
  role : MembershipRole
  active : Bool
  assignedBranches : List Nat

inductive ProposalStatus where
  | proposed | shortlisted | offered | placed | rejected
  deriving DecidableEq

/-- One joined proposal, staff profile, order, PII identity and tenant placement. -/
structure RevealContext where
  tenantId : Nat
  proposalId : Nat
  staffId : Nat
  status : ProposalStatus
  staffBranch : Nat
  orderBranch : Nat
  identityBranch : Nat
  activeTenant : Bool
  sharedPlacement : Bool

inductive AuthorizationKind where
  | candidateConsent
  | jitApproval (granteeId : Nat)
  deriving DecidableEq

structure Authorization where
  id : Nat
  tenantId : Nat
  staffId : Nat
  proposalId : Nat
  purposeCode : String
  kind : AuthorizationKind
  validFrom : Int
  expiresAt : Int
  revoked : Bool
  deriving DecidableEq

inductive RevealDecision where
  | incompletePrincipal | unsupportedPurpose | contextMismatch | noCurrentAuthorization
  | allowed (authorization : Authorization)
  deriving DecidableEq

private def claimedRole : String → Option MembershipRole
  | "Operator" | "tenant_operator" => some .operator
  | "BranchManager" | "tenant_branch_manager" => some .branchManager
  | "ComplianceOfficer" => some .finance
  | _ => none

private def approvedPurpose (code : String) : Bool :=
  code == "candidate_offer_call" || code == "contract_issuance" || code == "emergency_safety"

private def principalComplete (req : Request) : Bool :=
  req.tenantId.isSome && req.actorId.isSome && (claimedRole req.roleClaim).isSome && req.branchId.isSome

def contextBinding (req : Request) (ctx : RevealContext) (member : Membership) : Bool :=
  req.tenantId == some ctx.tenantId && member.tenantId == ctx.tenantId &&
  req.actorId == some member.userId && claimedRole req.roleClaim == some member.role &&
  member.active && ctx.activeTenant && ctx.sharedPlacement &&
  req.proposalId == some ctx.proposalId && req.staffId == some ctx.staffId &&
  ctx.status != .rejected &&
  req.branchId == some ctx.staffBranch && req.branchId == some ctx.orderBranch &&
  req.branchId == some ctx.identityBranch && member.assignedBranches.contains ctx.staffBranch

def authorizationBinding (req : Request) (role : MembershipRole) (checkedAt : Int)
    (auth : Authorization) : Bool :=
  req.tenantId == some auth.tenantId && req.staffId == some auth.staffId &&
  req.proposalId == some auth.proposalId && req.purposeCode == some auth.purposeCode &&
  !auth.revoked && decide (auth.validFrom ≤ checkedAt) && decide (checkedAt < auth.expiresAt) &&
  (match role, auth.kind with
  | .operator, .candidateConsent => true
  | .branchManager, .jitApproval grantee | .finance, .jitApproval grantee =>
      req.jitApprovalId == some auth.id && req.actorId == some grantee
  | _, _ => false)

private def authorizationBefore (left right : Authorization) : Bool :=
  decide (right.validFrom < left.validFrom ∨ left.validFrom = right.validFrom ∧ left.id ≤ right.id)

/-- The SQL orders current rows by most recent start, then lowest authorization ID. IDs abstract
    UUIDs in their database order. Table constraints (including JIT approver separation) are
    assumed for the input rows; they are not additional RPC filtering steps. -/
def selectAuthorization (req : Request) (role : MembershipRole) (checkedAt : Int)
    (authorizations : List Authorization) : Option Authorization :=
  ((authorizations.filter (authorizationBinding req role checkedAt)).mergeSort authorizationBefore).head?

/-- The binding guard of the isolated read-committed RPC, before the separate quota check.
    The second clock read rechecks the selected row after the row lock. -/
def revealBinding (req : Request) (ctx : Option RevealContext) (member : Option Membership)
    (authorizations : List Authorization) (checkedAt confirmedAt : Int) : RevealDecision :=
  if !principalComplete req then .incompletePrincipal
  else if !req.purposeCode.any approvedPurpose then .unsupportedPurpose
  else match ctx, member with
    | some ctx, some member =>
      if contextBinding req ctx member then
        match selectAuthorization req member.role checkedAt authorizations with
        | some auth => if confirmedAt < auth.expiresAt then .allowed auth else .noCurrentAuthorization
        | none => .noCurrentAuthorization
      else .contextMismatch
    | _, _ => .contextMismatch

theorem context_binding_iff (req : Request) (ctx : RevealContext) (member : Membership) :
    contextBinding req ctx member = true ↔
      req.tenantId = some ctx.tenantId ∧ member.tenantId = ctx.tenantId ∧
      req.actorId = some member.userId ∧ claimedRole req.roleClaim = some member.role ∧
      member.active = true ∧ ctx.activeTenant = true ∧ ctx.sharedPlacement = true ∧
      req.proposalId = some ctx.proposalId ∧ req.staffId = some ctx.staffId ∧
      ctx.status ≠ .rejected ∧
      req.branchId = some ctx.staffBranch ∧ req.branchId = some ctx.orderBranch ∧
      req.branchId = some ctx.identityBranch ∧ ctx.staffBranch ∈ member.assignedBranches := by
  simp [contextBinding, Bool.and_eq_true, and_assoc]

theorem authorization_binding_iff (req : Request) (role : MembershipRole) (checkedAt : Int)
    (auth : Authorization) :
    authorizationBinding req role checkedAt auth = true ↔
      req.tenantId = some auth.tenantId ∧ req.staffId = some auth.staffId ∧
      req.proposalId = some auth.proposalId ∧ req.purposeCode = some auth.purposeCode ∧
      auth.revoked = false ∧ auth.validFrom ≤ checkedAt ∧ checkedAt < auth.expiresAt ∧
      ((role = .operator ∧ auth.kind = .candidateConsent) ∨
        ∃ grantee, (role = .branchManager ∨ role = .finance) ∧ auth.kind = .jitApproval grantee ∧
          req.jitApprovalId = some auth.id ∧ req.actorId = some grantee) := by
  cases role <;> cases h : auth.kind <;>
    simp [authorizationBinding, h, Bool.and_eq_true, and_assoc]

theorem selected_authorization_binds (req : Request) (role : MembershipRole) (checkedAt : Int)
    (authorizations : List Authorization) (auth : Authorization)
    (h : selectAuthorization req role checkedAt authorizations = some auth) :
    auth ∈ authorizations ∧ authorizationBinding req role checkedAt auth = true := by
  unfold selectAuthorization at h
  obtain ⟨tail, hHead⟩ := List.head?_eq_some_iff.mp h
  have inSorted : auth ∈ ((authorizations.filter (authorizationBinding req role checkedAt)).mergeSort
      authorizationBefore) := by
    rw [hHead]
    exact List.mem_cons_self auth tail
  have inFiltered := List.mem_mergeSort.mp inSorted
  exact List.mem_filter.mp inFiltered

theorem reveal_binding_iff (req : Request) (ctx : Option RevealContext) (member : Option Membership)
    (authorizations : List Authorization) (checkedAt confirmedAt : Int) (auth : Authorization) :
    revealBinding req ctx member authorizations checkedAt confirmedAt = .allowed auth ↔
      principalComplete req = true ∧ req.purposeCode.any approvedPurpose = true ∧
      ∃ context membership, ctx = some context ∧ member = some membership ∧
        contextBinding req context membership = true ∧
        selectAuthorization req membership.role checkedAt authorizations = some auth ∧
        confirmedAt < auth.expiresAt := by
  cases hPrincipal : principalComplete req <;> cases hPurpose : req.purposeCode.any approvedPurpose <;>
    simp [revealBinding, hPrincipal, hPurpose]
  cases ctx <;> cases member <;> simp
  rename_i context membership
  cases hContext : contextBinding req context membership <;> simp [hContext]
  cases hSelect : selectAuthorization req membership.role checkedAt authorizations <;> simp
  rename_i selected
  by_cases hExpires : confirmedAt < selected.expiresAt
  · simp [hExpires, and_imp]
    intro h
    exact h ▸ hExpires
  · simp [hExpires, and_imp]
    intro h
    exact h ▸ hExpires

/-- A reveal can only return an actual current row for the exact tenant, target, proposal and
    approved purpose, through the same active actor and branch scope. -/
theorem reveal_binds_current_authorization (req : Request) (ctx : Option RevealContext)
    (member : Option Membership) (authorizations : List Authorization)
    (checkedAt confirmedAt : Int) (auth : Authorization) :
    revealBinding req ctx member authorizations checkedAt confirmedAt = .allowed auth →
      (auth.purposeCode = "candidate_offer_call" ∨ auth.purposeCode = "contract_issuance" ∨
        auth.purposeCode = "emergency_safety") ∧
      ∃ context membership, ctx = some context ∧ member = some membership ∧
        contextBinding req context membership = true ∧
        auth ∈ authorizations ∧ authorizationBinding req membership.role checkedAt auth = true ∧
        confirmedAt < auth.expiresAt := by
  intro h
  obtain ⟨_, hPurpose, context, membership, hCtx, hMember, hBinding, hSelect, hCurrent⟩ :=
    (reveal_binding_iff req ctx member authorizations checkedAt confirmedAt auth).mp h
  obtain ⟨hRecord, hAuth⟩ := selected_authorization_binds req membership.role checkedAt authorizations auth hSelect
  have hPurposeMatch := (authorization_binding_iff req membership.role checkedAt auth).mp hAuth |>.2.2.2.1
  rw [hPurposeMatch] at hPurpose
  exact ⟨by simpa [approvedPurpose, or_assoc] using hPurpose,
    context, membership, hCtx, hMember, hBinding, hRecord, hAuth, hCurrent⟩

end StaffMatchingSpec.PiiAuthorization
