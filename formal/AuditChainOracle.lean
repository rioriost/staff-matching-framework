import Lean
import StaffMatchingSpec.AuditChain

namespace AuditChainOracle

open Lean StaffMatchingSpec.AuditChain

private def tenants : List String := ["tenant-a", "tenant-b", "tenant-c", "tenant-empty"]

-- Symbolic fixture digests refer to actual Rust SHA-256 digests by source step.
private def fixtureDigest : Digest Nat :=
  fun tenant seq previous payload => s!"{tenant}/{seq}/{previous}/{payload}"

private abbrev Fixture := Record Nat

private def appendSteps : List Json × Ledger Nat := Id.run do
  let stream := ["tenant-a", "tenant-b", "tenant-a", "tenant-b", "tenant-a", "tenant-c"]
  let mut ledger : Ledger Nat := fun _ => []
  let mut steps := []
  for (source, tenant) in stream.enum do
    let row := nextRecord fixtureDigest tenant (ledger tenant) source
    let previous := (ledger tenant).find? (fun candidate => candidate.currentHash == row.prevHash)
    let previousHash := sqlPreviousHash genesis (previous.map (·.currentHash))
    let hashSource := (ledger tenant).find? (fun candidate => candidate.currentHash == previousHash)
    ledger := appendFor fixtureDigest ledger tenant source
    steps := Json.mkObj [
      ("source", toJson source), ("tenant", toJson tenant), ("sequence", toJson row.seq),
      ("previous_source", toJson (previous.map (·.payload))),
      ("previous_hash_source", toJson (hashSource.map (·.payload))),
      ("snapshots", toJson (tenants.map fun scope => Json.mkObj [
        ("tenant", toJson scope), ("sources", toJson ((ledger scope).map (·.payload))),
        ("verified", toJson (verify fixtureDigest scope (ledger scope))) ])) ] :: steps
  return (steps.reverse, ledger)

private inductive Edit
  | tenant (value : String)
  | sequence (value : Nat)
  | predecessor (source : Option Fixture)
  | stalePayload
  | badDigest

private def rehash (row : Fixture) : Fixture :=
  { row with currentHash := recordDigest fixtureDigest row }

private def Edit.apply (edit : Edit) (row : Fixture) : Fixture :=
  match edit with
  | .tenant value => rehash { row with tenant := value }
  | .sequence value => rehash { row with seq := value }
  | .predecessor source => rehash { row with prevHash := source.elim genesis (·.currentHash) }
  | .stalePayload => { row with payload := row.payload + 1 }
  | .badDigest => { row with currentHash := "corrupt" }

private def Edit.json : Edit → Json
  | .tenant value => Json.mkObj [("kind", toJson "tenant"), ("tenant", toJson value)]
  | .sequence value => Json.mkObj [("kind", toJson "sequence"), ("sequence", toJson value)]
  | .predecessor source =>
    Json.mkObj [("kind", toJson "predecessor"), ("source", toJson (source.map (·.payload)))]
  | .stalePayload => Json.mkObj [("kind", toJson "stale_payload")]
  | .badDigest => Json.mkObj [("kind", toJson "bad_digest")]

private def verificationCase (tenant label : String) (records : List (Fixture × Option Edit)) : Json :=
  let chain := records.map (fun (row, edit) => edit.elim row (·.apply row))
  Json.mkObj [
    ("tenant", toJson tenant), ("label", toJson label),
    ("records", toJson (records.map fun (row, edit) =>
      Json.mkObj [("source", toJson row.payload), ("edit", toJson (edit.map Edit.json))])),
    ("verified", toJson (verify fixtureDigest tenant chain))]

private def verificationCases (ledger : Ledger Nat) : List Json := Id.run do
  let mut cases := []
  for tenant in tenants do
    let chain := (ledger tenant).map (·, none)
    let add := verificationCase tenant
    cases := add "intact" chain :: cases
    if chain.isEmpty then continue
    let other := if tenant == "tenant-a" then "tenant-b" else "tenant-a"
    let otherChain := ledger other
    cases := add "foreign_snapshot" (otherChain.map (·, none)) :: cases
    for (index, item) in chain.enum do
      let row := item.1
      let before := chain.take index
      let after := chain.drop (index + 1)
      cases := add s!"prefix_{index}" before ::
        add s!"duplicate_{index}" (before ++ [item, item] ++ after) :: cases
      if let next :: rest := after then
        cases := add s!"drop_{index}" (before ++ after) ::
          add s!"swap_{index}" (before ++ [next, item] ++ rest) :: cases
      let edits := [
        ("tenant", Edit.tenant other), ("sequence_zero", Edit.sequence 0),
        ("sequence_gap", Edit.sequence (row.seq + 1)),
        ("foreign_predecessor", Edit.predecessor otherChain.head?),
        ("stale_payload", Edit.stalePayload), ("bad_digest", Edit.badDigest)]
      let edits := if index == 0 then edits else ("wrong_genesis", Edit.predecessor none) :: edits
      for (label, edit) in edits do
        cases := add s!"{label}_{index}" (before ++ [(row, some edit)] ++ after) :: cases
  return cases.reverse

def json : Json :=
  let (steps, ledger) := appendSteps
  let cases := verificationCases ledger
  Json.mkObj [("schema_version", toJson (1 : Nat)), ("genesis", toJson genesis),
    ("case_count", toJson (steps.length + cases.length)), ("append_steps", toJson steps),
    ("verification_cases", toJson cases)]

end AuditChainOracle
