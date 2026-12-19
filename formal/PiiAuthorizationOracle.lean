import StaffMatchingSpec.PiiAuthorization
import Lean.Data.Json

namespace PiiAuthorizationOracle

open StaffMatchingSpec.PiiAuthorization
open Lean (Json toJson)

private structure Case where
  request : Request
  context : RevealContext
  membership : Option Membership
  authorizations : List Authorization

private def context : RevealContext :=
  ⟨1, 20, 30, .proposed, 40, 40, 40, true, true⟩

private def membership (role : MembershipRole) : Membership :=
  ⟨1, 10, role, true, [40]⟩

private def consent (purpose : String) : Authorization :=
  ⟨50, 1, 30, 20, purpose, .candidateConsent, -1, 1, false⟩

private def jit (purpose : String) : Authorization :=
  { consent purpose with kind := .jitApproval 10 }

private def operator (purpose : String := "candidate_offer_call") (roleClaim : String := "Operator") :
    Case :=
  ⟨⟨some 1, some 10, roleClaim, some 40, some 30, some 20, some purpose, none⟩,
    context, some (membership .operator), [consent purpose]⟩

private def managed (purpose : String := "contract_issuance") (roleClaim : String := "BranchManager")
    (role : MembershipRole := .branchManager) : Case :=
  let op := operator purpose roleClaim
  { op with
    request := { op.request with jitApprovalId := some 50 }
    membership := some (membership role)
    authorizations := [jit purpose] }

private def positiveScopes : List (String × Case) :=
  ["candidate_offer_call", "contract_issuance", "emergency_safety"].flatMap fun purpose => [
    ("operator-" ++ purpose, operator purpose),
    ("tenant-operator-" ++ purpose, operator purpose "tenant_operator"),
    ("branch-manager-" ++ purpose, managed purpose),
    ("tenant-branch-manager-" ++ purpose, managed purpose "tenant_branch_manager"),
    ("compliance-officer-" ++ purpose, managed purpose "ComplianceOfficer" .finance)
  ]

private def contextCases : List (String × Case) :=
  let baseline := managed
  let req := baseline.request
  let approval := jit "contract_issuance"
  let member := membership .branchManager
  [
    ("missing-tenant", { baseline with request := { req with tenantId := none } }),
    ("missing-actor", { baseline with request := { req with actorId := none } }),
    ("missing-role", { baseline with request := { req with roleClaim := "" } }),
    ("missing-branch", { baseline with request := { req with branchId := none } }),
    ("missing-request-staff", { baseline with request := { req with staffId := none } }),
    ("missing-request-proposal", { baseline with request := { req with proposalId := none } }),
    ("missing-purpose", { baseline with request := { req with purposeCode := none } }),
    ("unsupported-purpose", { baseline with request := { req with purposeCode := some "Contract_issuance" } }),
    ("security-admin", { baseline with request := { req with roleClaim := "SecurityAdmin" } }),
    ("viewer", { baseline with request := { req with roleClaim := "Viewer" } }),
    ("unsupported-raw-finance", managed "contract_issuance" "tenant_finance" .finance),
    ("wrong-request-tenant", { baseline with
      request := { req with tenantId := some 2 }
      authorizations := [{ approval with tenantId := 2 }] }),
    ("suspended-tenant", { baseline with context := { context with activeTenant := false } }),
    ("dedicated-placement", { baseline with context := { context with sharedPlacement := false } }),
    ("missing-membership", { baseline with membership := none }),
    ("wrong-membership-tenant", { baseline with membership := some { member with tenantId := 2 } }),
    ("wrong-membership-actor", { baseline with membership := some { member with userId := 11 } }),
    ("inactive-membership", { baseline with membership := some { member with active := false } }),
    ("wrong-membership-role", { baseline with membership := some { member with role := .finance } }),
    ("no-assigned-branch", { baseline with membership := some { member with assignedBranches := [] } }),
    ("other-assigned-branch", { baseline with membership := some { member with assignedBranches := [41] } }),
    ("branch-among-assignments", { baseline with membership := some { member with assignedBranches := [41, 40] } }),
    ("wrong-profile-branch", { baseline with
      context := { context with staffBranch := 41 }
      membership := some { member with assignedBranches := [40, 41] } }),
    ("wrong-order-branch", { baseline with context := { context with orderBranch := 41 } }),
    ("wrong-identity-branch", { baseline with context := { context with identityBranch := 41 } }),
    ("wrong-request-staff", { baseline with
      request := { req with staffId := some 31 }
      authorizations := [{ approval with staffId := 31 }] }),
    ("wrong-request-proposal", { baseline with
      request := { req with proposalId := some 21 }
      authorizations := [{ approval with proposalId := 21 }] }),
    ("shortlisted-proposal", { baseline with context := { context with status := .shortlisted } }),
    ("offered-proposal", { baseline with context := { context with status := .offered } }),
    ("placed-proposal", { baseline with context := { context with status := .placed } }),
    ("rejected-proposal", { baseline with context := { context with status := .rejected } })
  ]

private def commonAuthorizationCases (labelPrefix : String) (baseline : Case)
    (approval : Authorization) : List (String × Case) :=
  [
    ("missing", []),
    ("wrong-tenant", [{ approval with tenantId := 2 }]),
    ("wrong-staff", [{ approval with staffId := 31 }]),
    ("wrong-proposal", [{ approval with proposalId := 21 }]),
    ("wrong-allowed-purpose", [{ approval with purposeCode := "emergency_safety" }]),
    ("revoked", [{ approval with revoked := true }]),
    ("future", [{ approval with validFrom := 1, expiresAt := 2 }]),
    ("expired", [{ approval with validFrom := -2, expiresAt := -1 }])
  ].map fun (name, rows) => (labelPrefix ++ name, { baseline with authorizations := rows })

private def authorizationCases : List (String × Case) :=
  let op := operator
  let approval := consent "candidate_offer_call"
  let manager := managed
  let ticket := jit "contract_issuance"
  commonAuthorizationCases "consent-" op approval ++
  commonAuthorizationCases "jit-" manager ticket ++ [
    ("jit-wrong-grantee", { manager with authorizations := [{ ticket with kind := .jitApproval 11 }] }),
    ("jit-no-supplied-id", { manager with request := { manager.request with jitApprovalId := none } }),
    ("jit-wrong-supplied-id", { manager with request := { manager.request with jitApprovalId := some 51 } }),
    ("jit-id-selects-only-its-own-row", { manager with authorizations :=
      [{ ticket with id := 51, validFrom := -1 }, { ticket with validFrom := -2 }] }),
    ("manager-cannot-use-consent-id", { manager with authorizations := [consent "contract_issuance"] }),
    ("operator-cannot-use-jit-id", { op with
      request := { op.request with jitApprovalId := some 50 }
      authorizations := [jit "candidate_offer_call"] }),
    ("operator-ignores-supplied-jit-id", { op with
      request := { op.request with jitApprovalId := some 51 }
      authorizations := [{ jit "candidate_offer_call" with id := 51 }, approval] }),
    ("consent-prefers-latest-start", { op with authorizations :=
      [{ approval with id := 49, validFrom := -2 }, approval] }),
    ("consent-breaks-start-tie-by-lowest-id", { op with authorizations :=
      [{ approval with id := 51 }, approval] }),
    ("consent-skips-newer-revoked-row", { op with authorizations :=
      [{ approval with id := 49, revoked := true }, { approval with validFrom := -2 }] })
  ]

private def cases : List (String × Case) := positiveScopes ++ contextCases ++ authorizationCases

private def roleCode : MembershipRole → String
  | .operator => "tenant_operator"
  | .branchManager => "tenant_branch_manager"
  | .finance => "tenant_finance"

private def proposalStatus : ProposalStatus → String
  | .proposed => "proposed"
  | .shortlisted => "shortlisted"
  | .offered => "offered"
  | .placed => "placed"
  | .rejected => "rejected"

private def requestJson (r : Request) : Json :=
  Json.mkObj [
    ("tenant_id", toJson r.tenantId), ("actor_id", toJson r.actorId),
    ("role_claim", toJson r.roleClaim), ("branch_id", toJson r.branchId),
    ("staff_id", toJson r.staffId), ("proposal_id", toJson r.proposalId),
    ("purpose_code", toJson r.purposeCode), ("jit_approval_id", toJson r.jitApprovalId)
  ]

private def membershipJson (m : Membership) : Json :=
  Json.mkObj [
    ("tenant_id", toJson m.tenantId), ("user_id", toJson m.userId),
    ("role_code", toJson (roleCode m.role)), ("active", toJson m.active),
    ("assigned_branches", toJson m.assignedBranches)
  ]

private def contextJson (c : RevealContext) : Json :=
  Json.mkObj [
    ("tenant_id", toJson c.tenantId), ("proposal_id", toJson c.proposalId),
    ("staff_id", toJson c.staffId), ("status", toJson (proposalStatus c.status)),
    ("staff_branch", toJson c.staffBranch), ("order_branch", toJson c.orderBranch),
    ("identity_branch", toJson c.identityBranch), ("active_tenant", toJson c.activeTenant),
    ("shared_placement", toJson c.sharedPlacement)
  ]

private def authorizationJson (a : Authorization) : Json :=
  let (kind, grantee) : String × Option Nat := match a.kind with
    | .candidateConsent => ("candidate_consent", none)
    | .jitApproval id => ("jit_approval", some id)
  Json.mkObj [
    ("id", toJson a.id), ("tenant_id", toJson a.tenantId),
    ("staff_id", toJson a.staffId), ("proposal_id", toJson a.proposalId),
    ("purpose_code", toJson a.purposeCode), ("kind", toJson kind), ("grantee_id", toJson grantee),
    ("valid_from_hours", toJson a.validFrom), ("expires_at_hours", toJson a.expiresAt),
    ("revoked", toJson a.revoked)
  ]

private def expectation (result : RevealDecision) : String × Option Nat :=
  match result with
  | .incompletePrincipal => ("incomplete_principal", none)
  | .unsupportedPurpose => ("unsupported_purpose", none)
  | .contextMismatch => ("context_mismatch", none)
  | .noCurrentAuthorization => ("no_current_authorization", none)
  | .allowed a => ("allowed", some a.id)

private def row (caseId : Nat) (label : String) (c : Case) : Json :=
  let (result, authId) :=
    expectation (revealBinding c.request (some c.context) c.membership c.authorizations 0 0)
  Json.mkObj [
    ("case_id", toJson caseId), ("label", toJson label), ("request", requestJson c.request),
    ("context", contextJson c.context), ("membership", (c.membership.map membershipJson).getD Json.null),
    ("authorizations", .arr (c.authorizations.map authorizationJson).toArray),
    ("expected_result", toJson result), ("expected_authorization_id", toJson authId)
  ]

def json : Json :=
  Json.mkObj [
    ("schema_version", toJson (1 : Nat)), ("case_count", toJson cases.length),
    ("cases", .arr (cases.enum.map (fun (n, label, c) => row (n + 1) label c)).toArray)
  ]

end PiiAuthorizationOracle
