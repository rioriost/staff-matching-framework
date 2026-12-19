import Lean
import StaffMatchingSpec

open Lean Elab Command

private def policyName (name : Name) : String :=
  (name.replacePrefix `StaffMatchingSpec .anonymous).toString

run_cmd do
  let allowed := [`propext, `Quot.sound, `Classical.choice]
  let env ← getEnv
  for moduleName in env.allImportedModuleNames do
    if (`StaffMatchingSpec).isPrefixOf moduleName then
      liftIO (IO.println s!"MODULE {moduleName}")
  for (name, entry) in env.constants.toList do
    if let some idx := env.getModuleIdxFor? name then
      let moduleName := env.allImportedModuleNames[idx.toNat]!
      unless (`StaffMatchingSpec).isPrefixOf moduleName do continue
      let isPublic := !name.isInternal && !name.isImplementationDetail &&
        (name.getPrefix == `StaffMatchingSpec || (← findDeclarationRangesCore? name).isSome)
      match entry with
      | .axiomInfo info =>
        -- Unsafe compiler stubs cannot be used by a kernel-checked proof.
        unless info.isUnsafe do throwError m!"Unexpected axiom: {name}"
      | .thmInfo info =>
        for axiomName in ← Lean.collectAxioms name do
          unless allowed.contains axiomName do
            throwError m!"{name} depends on an unapproved axiom: {axiomName}"
        if isPublic then
          let uses := info.type.getUsedConstants.toList.filterMap fun used =>
            if (`StaffMatchingSpec).isPrefixOf used then some (policyName used) else none
          unless (`StaffMatchingSpec).isPrefixOf name do
            throwError m!"Public specification theorem outside StaffMatchingSpec: {name}"
          liftIO (IO.println (String.intercalate " " (["THEOREM", moduleName.toString, policyName name] ++ uses)))
      | .defnInfo _ | .opaqueInfo _ =>
        if isPublic && !env.isProjectionFn name && !(← liftCoreM (Meta.isInstance name)) then
          unless (`StaffMatchingSpec).isPrefixOf name do
            throwError m!"Public policy definition outside StaffMatchingSpec: {name}"
          liftIO (IO.println s!"DEFINITION {moduleName} {policyName name}")
      | _ => pure ()
