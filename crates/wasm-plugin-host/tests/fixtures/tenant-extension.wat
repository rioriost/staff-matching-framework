(component
  ;; additional imports
  (type $strings (list string))
  (type $candidate (record
    (field "staff-id" string)
    (field "skill-score" f64)
    (field "commute-minutes" u32)
    (field "hourly-wage-expectation" u32)
    (field "certifications" $strings)
    (field "shift-preference-match" f64)))
  (type $job (record
    (field "job-id" string)
    (field "category-code" string)
    (field "offered-hourly-wage" u32)
    (field "required-certifications" $strings)
    (field "hazard-level" u8)
    (field "night-shift-required" bool)))
  (type $adjustment (record
    (field "delta" f64)
    (field "reason-code" string)
    (field "explanation" string)))
  (type $violation (record
    (field "rule-code" string)
    (field "severity" string)
    (field "message" string)))
  (type $score-result (result $adjustment (error string)))
  (type $violations (list $violation))
  (type $score-hook (func
    (param "candidate" $candidate) (param "job" $job)
    (result $score-result)))
  (type $compliance-hook (func
    (param "candidate" $candidate) (param "job" $job)
    (result $violations)))

  (core module $guest
    (memory (export "memory") 1)
    (global $heap (mut i32) (i32.const 2048))
    (global $scored (mut i32) (i32.const 0))

    (data (i32.const 128) "bonus")
    (data (i32.const 192) "license")
    (data (i32.const 208) "error")
    (data (i32.const 224) "License expired")
    (data (i32.const 256) "training")
    (data (i32.const 272) "warning")
    (data (i32.const 288) "Training due soon")
    (data (i32.const 512) "fixture score above the cap")

    ;; Bump-allocate the fresh, aligned buffers used to lower fixture inputs.
    (func (export "realloc") (param i32 i32) (param $align i32) (param $size i32)
      (result i32)
      (local $ptr i32)
      (local.set $ptr
        (i32.and
          (i32.add (global.get $heap) (i32.sub (local.get $align) (i32.const 1)))
          (i32.sub (i32.const 0) (local.get $align))))
      (global.set $heap (i32.add (local.get $ptr) (local.get $size)))
      (local.get $ptr))

    (func $write-string (param $addr i32) (param $ptr i32) (param $len i32)
      (i32.store (local.get $addr) (local.get $ptr))
      (i32.store offset=4 (local.get $addr) (local.get $len)))

    ;; Both signatures exceed the canonical ABI flat parameter and result limits.
    (func (export "score") (param $params i32) (result i32)
      (local $remaining i32)
      ;; The commute-minutes field of the indirectly passed candidate is at offset 16.
      (if (i32.eq (i32.load offset=16 (local.get $params)) (i32.const -1))
        (then
          (local.set $remaining (i32.const 1000000))
          (loop $consume
            (local.set $remaining (i32.sub (local.get $remaining) (i32.const 1)))
            (br_if $consume (local.get $remaining)))))
      (if (global.get $scored) (then unreachable))
      (global.set $scored (i32.const 1))
      ;; The ok discriminant is followed by an aligned score-adjustment.
      (i32.store8 (i32.const 0) (i32.const 0))
      (f64.store (i32.const 8) (f64.const 0.35))
      (call $write-string (i32.const 16) (i32.const 128) (i32.const 5))
      (call $write-string (i32.const 24) (i32.const 512) (i32.const 27))
      (i32.const 0))

    (func (export "validate") (param i32) (result i32)
      ;; List descriptor at 32, with two 24-byte records starting at 64.
      (i32.store (i32.const 32) (i32.const 64))
      (i32.store (i32.const 36) (i32.const 2))
      (call $write-string (i32.const 64) (i32.const 192) (i32.const 7))
      (call $write-string (i32.const 72) (i32.const 208) (i32.const 5))
      (call $write-string (i32.const 80) (i32.const 224) (i32.const 15))
      (call $write-string (i32.const 88) (i32.const 256) (i32.const 8))
      (call $write-string (i32.const 96) (i32.const 272) (i32.const 7))
      (call $write-string (i32.const 104) (i32.const 288) (i32.const 17))
      (i32.const 32)))

  (core instance $core (instantiate $guest))
  (alias core export $core "memory" (core memory $memory))
  (alias core export $core "realloc" (core func $realloc))
  (func $score (type $score-hook)
    (canon lift (core func $core "score")
      (memory $memory) (realloc $realloc)))
  (func $validate (type $compliance-hook)
    (canon lift (core func $core "validate")
      (memory $memory) (realloc $realloc)))

  (instance $scoring
    (export "candidate-context" (type $candidate))
    (export "job-order-context" (type $job))
    (export "score-adjustment" (type $adjustment))
    (export "compute-adjustment" (func $score)))
  (export "staffmatch:extensibility/scoring-hook@1.0.0" (instance $scoring))

  (instance $compliance
    (export "candidate-context" (type $candidate))
    (export "job-order-context" (type $job))
    (export "validation-violation" (type $violation))
    (export "validate-assignment" (func $validate)))
  (export "staffmatch:extensibility/compliance-hook@1.0.0" (instance $compliance))
)
