import StaffMatchingSpec.TenancyAndPii

namespace StaffMatchingSpec.GovernanceTags

inductive GovernanceSurface where
  | azureTags
  | containerMetadata

def governanceKeys : GovernanceSurface → List String
  | .azureTags => ["SecurityControl", "CostControl"]
  | .containerMetadata => ["securityControl", "costControl"]

private abbrev Fields := List (String × String)
private abbrev Layers := List (Option Fields)

def mandatoryAzureTags (tenantSlug : String) (mode : IsolationMode) : Fields :=
  (governanceKeys .azureTags).map (fun key => (key, "Ignore")) ++
    [("Project", "staff-matching-framework"), ("ManagedBy", "azd-bicep-stacks"),
     ("TenantSlug", tenantSlug), ("IsolationMode", match mode with
       | .SharedPoolRls => "SharedPoolRls"
       | .DeploymentStamp => "DeploymentStamp")]

private def lookup (key : String) : Fields → Option String
  | [] => none
  | (name, value) :: rest => if name = key then some value else lookup key rest

private def evalLayers (caller : String → Option String) (key : String) : Layers → Option String
  | [] => none
  | none :: rest => (caller key).orElse (fun _ => evalLayers caller key rest)
  | some fields :: rest => (lookup key fields).orElse (fun _ => evalLayers caller key rest)

/-- ARM object-`union` layers in argument order; `none` is an arbitrary caller tag object. -/
def evaluateCompiledTag (caller : String → Option String) (layers : Layers) (key : String) :
    Option String :=
  evalLayers caller key layers.reverse

private def guaranteedTag (key : String) : Layers → Option String
  | [] | none :: _ => none
  | some fields :: rest => (lookup key fields).orElse (fun _ => guaranteedTag key rest)

def checkCompiledGovernanceTags (surface : GovernanceSurface) (layers : Layers) : Bool :=
  (governanceKeys surface).all (fun key => guaranteedTag key layers.reverse == some "Ignore")

private theorem guarantee_iff (key : String) (layers : Layers) :
    guaranteedTag key layers = some "Ignore" ↔
      ∀ caller, evalLayers caller key layers = some "Ignore" := by
  induction layers with
  | nil =>
    simp only [guaranteedTag, evalLayers, false_iff, reduceCtorEq]
    exact fun h => h (fun _ => none)
  | cons layer rest ih =>
    cases layer with
    | none =>
      simp only [guaranteedTag, evalLayers, false_iff, reduceCtorEq]
      exact fun h => by simpa [Option.orElse] using h (fun _ => some "Reject")
    | some fields =>
      cases h : lookup key fields with
      | none => simpa [guaranteedTag, evalLayers, h, Option.orElse] using ih
      | some value => simp [guaranteedTag, evalLayers, h, Option.orElse]

theorem compiled_governance_tags_iff (surface : GovernanceSurface) (layers : Layers) :
    checkCompiledGovernanceTags surface layers = true ↔
      ∀ caller key, key ∈ governanceKeys surface →
        evaluateCompiledTag caller layers key = some "Ignore" := by
  simp only [checkCompiledGovernanceTags, List.all_eq_true, beq_iff_eq, guarantee_iff,
    evaluateCompiledTag]
  exact ⟨fun h caller key present => h key present caller,
    fun h key present caller => h caller key present⟩

theorem mandatory_azure_tags_preserve_governance (slug : String) (mode : IsolationMode) :
    checkCompiledGovernanceTags .azureTags [some (mandatoryAzureTags slug mode)] = true := by
  cases mode <;> rfl

end StaffMatchingSpec.GovernanceTags
