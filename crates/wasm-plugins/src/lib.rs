#![cfg_attr(all(test, coverage_nightly), feature(coverage_attribute))]

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use staff_matching_domain::{JobRequisition, StaffProfile};

pub const MAX_PLUGIN_DELTA_BP: i32 = 1500;
pub const DEFAULT_FUEL_BUDGET: u64 = 50_000;
pub const DEFAULT_MEMORY_LIMIT_MB: u32 = 16;

/// Exact Lean 4 `clampPluginDeltaBp` implementation (`INV-WASM-05`).
/// Proven in `StaffMatchingSpec/LaborLawAndMatching.lean` to guarantee
/// `-1500 <= clamp_plugin_delta_bp(raw) <= 1500` (`[-0.15, +0.15]`).
pub fn clamp_plugin_delta_bp(raw_delta_bp: i32) -> i32 {
    raw_delta_bp.clamp(-MAX_PLUGIN_DELTA_BP, MAX_PLUGIN_DELTA_BP)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TenantPluginDescriptor {
    pub plugin_name: String,
    pub version: String,
    pub wit_world: String,
    pub sha256_digest: String,
    pub wasm_size_bytes: usize,
    pub fuel_budget: u64,
    pub max_memory_mb: u32,
    pub description_ja: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PluginExecutionReceipt {
    pub plugin_name: String,
    /// `None` when no Wasm result was returned, even if the applied fallback is zero.
    pub raw_delta_bp: Option<i32>,
    pub clamped_delta_bp: i32,
    pub clamped_delta_score: f64,
    pub fuel_consumed: u64,
    pub fuel_budget: u64,
    pub trapped_or_timed_out: bool,
    pub badge_label_ja: Option<String>,
    pub audit_reason_ja: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WasmVmError {
    InvalidMagicOrVersion,
    ForbiddenImportSection,
    MemoryLimitExceeded { pages: u32, max_pages: u32 },
    MalformedModule(&'static str),
    ExportNotFound,
    OutOfFuel { consumed: u64 },
    StackUnderflow,
    TrapUnreachable,
}

impl PluginExecutionReceipt {
    fn from_execution(
        plugin_name: &str,
        result: Result<(i32, u64), WasmVmError>,
        fuel_budget: u64,
        badge: Option<String>,
        reason: String,
    ) -> Self {
        let (raw_delta_bp, fuel_consumed, badge_label_ja, audit_reason_ja) = match result {
            Ok((raw, fuel)) => (Some(raw), fuel, badge, reason),
            Err(WasmVmError::OutOfFuel { consumed }) => (
                None,
                consumed,
                Some("Wasm Fuel上限超過 (0.0)".into()),
                "Wasm燃料上限に到達したため実行を中断し、基本スコアを維持".into(),
            ),
            Err(error) => (
                None,
                0,
                Some("Wasm Trap発生 (0.0)".into()),
                format!("Wasm実行時エラー ({error:?}) により基本スコアを維持"),
            ),
        };
        let clamped_delta_bp = raw_delta_bp.map_or(0, clamp_plugin_delta_bp);
        Self {
            plugin_name: plugin_name.to_owned(),
            raw_delta_bp,
            clamped_delta_bp,
            clamped_delta_score: f64::from(clamped_delta_bp) / 10_000.0,
            fuel_consumed,
            fuel_budget,
            trapped_or_timed_out: raw_delta_bp.is_none(),
            badge_label_ja,
            audit_reason_ja,
        }
    }
}

/// Decodes an unsigned LEB128 integer from a WebAssembly binary stream.
fn read_uleb128(bytes: &[u8], pos: &mut usize) -> Result<u32, WasmVmError> {
    let mut result = 0u32;
    let mut shift = 0u32;
    loop {
        if *pos >= bytes.len() {
            return Err(WasmVmError::MalformedModule("unexpected EOF in uleb128"));
        }
        let byte = bytes[*pos];
        *pos += 1;
        if shift == 28 && byte > 0x0f {
            return Err(WasmVmError::MalformedModule("uleb128 overflow"));
        }
        result |= ((byte & 0x7f) as u32) << shift;
        if (byte & 0x80) == 0 {
            return Ok(result);
        }
        shift += 7;
    }
}

/// Decodes a signed 32-bit LEB128 integer (`i32.const` immediate) from a WebAssembly binary stream.
fn read_sleb128_i32(bytes: &[u8], pos: &mut usize) -> Result<i32, WasmVmError> {
    let mut result = 0i64;
    let mut shift = 0u32;
    let mut byte: u8;
    loop {
        if *pos >= bytes.len() {
            return Err(WasmVmError::MalformedModule("unexpected EOF in sleb128"));
        }
        byte = bytes[*pos];
        *pos += 1;
        result |= ((byte & 0x7f) as i64) << shift;
        shift += 7;
        if (byte & 0x80) == 0 {
            break;
        }
        if shift >= 35 {
            return Err(WasmVmError::MalformedModule("sleb128 overflow"));
        }
    }
    if (byte & 0x40) != 0 {
        result |= !0i64 << shift;
    }
    i32::try_from(result).map_err(|_| WasmVmError::MalformedModule("sleb128 overflow"))
}

fn push_uleb128(buf: &mut Vec<u8>, mut value: u32) {
    while value >= 0x80 {
        buf.push((value as u8 & 0x7f) | 0x80);
        value >>= 7;
    }
    buf.push(value as u8);
}

fn push_sleb128_i32(buf: &mut Vec<u8>, mut val: i32) {
    loop {
        let mut byte = (val & 0x7f) as u8;
        val >>= 7;
        let done = (val == 0 && (byte & 0x40) == 0) || (val == -1 && (byte & 0x40) != 0);
        if !done {
            byte |= 0x80;
        }
        buf.push(byte);
        if done {
            break;
        }
    }
}

/// Assembles a standard WebAssembly MVP binary module (`\0asm\x01\x00\x00\x00`) with:
/// - Type 0: `(func (param i32 i32 i32) (result i32))`
/// - Memory: 1 page initial, `max_pages` max
/// - Export: `"evaluate"` -> Func 0
/// - Code: `body_instructions`
///
/// # Panics
///
/// If the assembled function body or code section exceeds the Wasm
/// `u32` size limit.
pub fn assemble_scoring_wasm_module(body_instructions: &[u8], max_pages: u32) -> Vec<u8> {
    let mut wasm = Vec::new();
    // Magic `\0asm` + Version 1
    wasm.extend_from_slice(b"\x00asm\x01\x00\x00\x00");

    // Section 1: Type section `(func (param i32 i32 i32) (result i32))`
    let type_sec = [
        0x01, // 1 type
        0x60, // func
        0x03, 0x7f, 0x7f, 0x7f, // 3 params: i32, i32, i32
        0x01, 0x7f, // 1 result: i32
    ];
    wasm.push(0x01);
    wasm.push(type_sec.len() as u8);
    wasm.extend_from_slice(&type_sec);

    // Section 3: Function section (1 function using type 0)
    let func_sec = [0x01, 0x00];
    wasm.push(0x03);
    wasm.push(func_sec.len() as u8);
    wasm.extend_from_slice(&func_sec);

    // Section 5: Memory section (limits: has_max=1, min=1, max=max_pages)
    let mut mem_sec = vec![0x01, 0x01, 0x01];
    push_uleb128(&mut mem_sec, max_pages);
    wasm.push(0x05);
    wasm.push(mem_sec.len() as u8);
    wasm.extend_from_slice(&mem_sec);

    // Section 7: Export section (`"evaluate"` -> func 0)
    let mut exp_sec = vec![0x01, 0x08];
    exp_sec.extend_from_slice(b"evaluate");
    exp_sec.push(0x00); // func export
    exp_sec.push(0x00); // func index 0
    wasm.push(0x07);
    wasm.push(exp_sec.len() as u8);
    wasm.extend_from_slice(&exp_sec);

    // Section 10: Code section
    let mut func_body = vec![0x00]; // 0 local declarations
    func_body.extend_from_slice(body_instructions);
    func_body.push(0x0b); // end
    let mut code_sec = vec![0x01]; // 1 function body
    push_uleb128(
        &mut code_sec,
        u32::try_from(func_body.len()).expect("Wasm function body exceeds u32 size limit"),
    );
    code_sec.extend_from_slice(&func_body);
    wasm.push(0x0a);
    push_uleb128(
        &mut wasm,
        u32::try_from(code_sec.len()).expect("Wasm code section exceeds u32 size limit"),
    );
    wasm.extend_from_slice(&code_sec);

    wasm
}

/// Builds the real WebAssembly bytecode (`\0asm`) for a tenant plugin that returns:
/// `if param0 (qual_match) && param1 (isco_match) { match_bp } else { fallback_bp }`
fn build_conditional_plugin_wasm(match_bp: i32, fallback_bp: i32) -> Vec<u8> {
    let mut code = vec![
        0x20, 0x00, // local.get 0 (has_qual)
        0x20, 0x01, // local.get 1 (isco_match)
        0x71, // i32.and
        0x04, 0x7f, // if (result i32)
        0x41, // i32.const match_bp
    ];
    push_sleb128_i32(&mut code, match_bp);
    code.push(0x05); // else
    code.push(0x41); // i32.const fallback_bp
    push_sleb128_i32(&mut code, fallback_bp);
    code.push(0x0b); // end
    assemble_scoring_wasm_module(&code, 256)
}

/// Builds a WebAssembly module containing an unbounded loop (`loop ... br 0 end`)
/// to verify deterministic instruction-fuel exhaustion (`INV-WASM-01`).
pub fn build_infinite_loop_wasm() -> Vec<u8> {
    let code = vec![
        0x03, 0x40, // loop (empty block type)
        0x20, 0x00, // local.get 0
        0x41, 0x01, // i32.const 1
        0x6a, // i32.add
        0x21, 0x00, // local.set 0
        0x0c, 0x00, // br 0 (unconditional jump back to loop start)
        0x0b, // end loop
        0x20, 0x00, // local.get 0
    ];
    assemble_scoring_wasm_module(&code, 256)
}

/// Executes the demo's single-function scoring bytecode with deterministic fuel accounting.
/// Only the three i32 parameters are supported as locals; this is not a general Wasm validator.
/// Returns `(raw_return_i32, fuel_consumed)`.
pub fn execute_wasm_scoring_module(
    wasm_bytes: &[u8],
    args: [i32; 3],
    fuel_budget: u64,
    max_memory_mb: u32,
) -> Result<(i32, u64), WasmVmError> {
    if wasm_bytes.len() < 8 || &wasm_bytes[0..8] != b"\x00asm\x01\x00\x00\x00" {
        return Err(WasmVmError::InvalidMagicOrVersion);
    }

    let max_allowed_pages = max_memory_mb.saturating_mul(16); // 64 KiB per Wasm page
    let mut pos = 8usize;
    let mut has_evaluate_export = false;
    let mut code_slice: Option<&[u8]> = None;

    while pos < wasm_bytes.len() {
        let sec_id = wasm_bytes[pos];
        pos += 1;
        let sec_len = read_uleb128(wasm_bytes, &mut pos)? as usize;
        if sec_len > wasm_bytes.len() - pos {
            return Err(WasmVmError::MalformedModule(
                "section exceeds binary length",
            ));
        }
        let sec_end = pos + sec_len;
        let section = &wasm_bytes[pos..sec_end];

        match sec_id {
            // INV-WASM-02: Zero ambient WASI or host imports permitted
            0x02 => return Err(WasmVmError::ForbiddenImportSection),
            // INV-WASM-03: Enforce linear memory ceiling (<= 16 MiB = 256 pages)
            0x05 => {
                let mut mpos = 0;
                let count = read_uleb128(section, &mut mpos)?;
                for _ in 0..count {
                    let flags = read_uleb128(section, &mut mpos)?;
                    let min_pages = read_uleb128(section, &mut mpos)?;
                    if min_pages > max_allowed_pages {
                        return Err(WasmVmError::MemoryLimitExceeded {
                            pages: min_pages,
                            max_pages: max_allowed_pages,
                        });
                    }
                    if flags != 1 {
                        return Err(WasmVmError::MalformedModule(
                            "expected bounded 32-bit linear memory",
                        ));
                    }
                    let max_pages = read_uleb128(section, &mut mpos)?;
                    if max_pages < min_pages {
                        return Err(WasmVmError::MalformedModule("memory maximum below minimum"));
                    }
                    if max_pages > max_allowed_pages {
                        return Err(WasmVmError::MemoryLimitExceeded {
                            pages: max_pages,
                            max_pages: max_allowed_pages,
                        });
                    }
                }
            }
            0x07 => {
                let mut epos = 0;
                let count = read_uleb128(section, &mut epos)?;
                for _ in 0..count {
                    let name_len = read_uleb128(section, &mut epos)? as usize;
                    if name_len >= section.len() - epos {
                        return Err(WasmVmError::MalformedModule("export entry truncated"));
                    }
                    let name = &section[epos..epos + name_len];
                    epos += name_len;
                    let kind = section[epos];
                    epos += 1;
                    let idx = read_uleb128(section, &mut epos)?;
                    if name == b"evaluate" && kind == 0x00 {
                        if idx != 0 {
                            return Err(WasmVmError::MalformedModule(
                                "evaluate must be function 0",
                            ));
                        }
                        has_evaluate_export = true;
                    }
                }
            }
            0x0a => {
                let mut cpos = 0;
                if read_uleb128(section, &mut cpos)? != 1 {
                    return Err(WasmVmError::MalformedModule("expected one function body"));
                }
                let body_size = read_uleb128(section, &mut cpos)? as usize;
                if body_size > section.len() - cpos {
                    return Err(WasmVmError::MalformedModule("function body truncated"));
                }
                let body = &section[cpos..cpos + body_size];
                let mut body_pos = 0;
                if read_uleb128(body, &mut body_pos)? != 0 {
                    return Err(WasmVmError::MalformedModule(
                        "local declarations unsupported",
                    ));
                }
                code_slice = Some(&body[body_pos..]);
            }
            _ => {}
        }
        pos = sec_end;
    }

    if !has_evaluate_export {
        return Err(WasmVmError::ExportNotFound);
    }
    let instrs = code_slice.ok_or(WasmVmError::MalformedModule("missing code section"))?;
    if instrs.last() != Some(&0x0b) {
        return Err(WasmVmError::MalformedModule("missing function end"));
    }

    // Execute instructions with deterministic per-opcode fuel accounting
    let mut locals = args;
    let mut stack: Vec<i32> = Vec::with_capacity(32);
    // Control frames: `(is_loop, start_ip)`
    let mut ctrl_stack: Vec<(bool, usize)> = Vec::new();
    let mut ip = 0usize;
    let mut fuel_used = 0u64;

    while ip < instrs.len() {
        if fuel_used == fuel_budget {
            return Err(WasmVmError::OutOfFuel {
                consumed: fuel_budget,
            });
        }
        fuel_used += 1;

        let op = instrs[ip];
        ip += 1;

        match op {
            0x00 => return Err(WasmVmError::TrapUnreachable),
            0x01 => {} // nop
            0x02 => {
                // block
                let _block_type = instrs[ip];
                ip += 1;
                ctrl_stack.push((false, ip));
            }
            0x03 => {
                // loop
                let _block_type = instrs[ip];
                ip += 1;
                ctrl_stack.push((true, ip));
            }
            0x04 => {
                // if
                let _block_type = instrs[ip];
                ip += 1;
                let cond = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                ctrl_stack.push((false, ip));
                if cond == 0 {
                    // scan forward to matching `else` (0x05) or `end` (0x0b)
                    let mut depth = 0usize;
                    while ip < instrs.len() {
                        let b = instrs[ip];
                        ip += 1;
                        match b {
                            0x41 => {
                                let _ = read_sleb128_i32(instrs, &mut ip)?;
                            }
                            0x20 | 0x21 | 0x22 | 0x0c | 0x0d => {
                                let _ = read_uleb128(instrs, &mut ip)?;
                            }
                            0x02..=0x04 => {
                                ip += 1;
                                depth += 1;
                            }
                            0x05 if depth == 0 => break,
                            0x0b => {
                                if depth == 0 {
                                    ctrl_stack.pop();
                                    break;
                                }
                                depth -= 1;
                            }
                            _ => {}
                        }
                    }
                }
            }
            0x05 => {
                // else reached after executing `then` branch -> skip to matching `end` (0x0b)
                let mut depth = 0usize;
                while ip < instrs.len() {
                    let b = instrs[ip];
                    ip += 1;
                    match b {
                        0x41 => {
                            let _ = read_sleb128_i32(instrs, &mut ip)?;
                        }
                        0x20 | 0x21 | 0x22 | 0x0c | 0x0d => {
                            let _ = read_uleb128(instrs, &mut ip)?;
                        }
                        0x02..=0x04 => {
                            ip += 1;
                            depth += 1;
                        }
                        0x0b => {
                            if depth == 0 {
                                ctrl_stack.pop();
                                break;
                            }
                            depth -= 1;
                        }
                        _ => {}
                    }
                }
            }
            0x0b => {
                if ctrl_stack.is_empty() {
                    if ip != instrs.len() {
                        return Err(WasmVmError::MalformedModule(
                            "instructions after function end",
                        ));
                    }
                    return Ok((stack.pop().ok_or(WasmVmError::StackUnderflow)?, fuel_used));
                }
                ctrl_stack.pop();
            }
            0x0c => {
                // br label_idx
                let depth = read_uleb128(instrs, &mut ip)? as usize;
                let target_idx = ctrl_stack
                    .len()
                    .checked_sub(1 + depth)
                    .ok_or(WasmVmError::MalformedModule("invalid br depth"))?;
                let (is_loop, loop_start) = ctrl_stack[target_idx];
                ctrl_stack.truncate(target_idx + 1);
                if is_loop {
                    ip = loop_start;
                } else {
                    return Err(WasmVmError::MalformedModule(
                        "branch to non-loop label unsupported",
                    ));
                }
            }
            0x0f => return Ok((stack.pop().ok_or(WasmVmError::StackUnderflow)?, fuel_used)),
            0x20 => {
                // local.get
                let idx = read_uleb128(instrs, &mut ip)? as usize;
                let value = locals
                    .get(idx)
                    .ok_or(WasmVmError::MalformedModule("undeclared local"))?;
                stack.push(*value);
            }
            0x21 => {
                // local.set
                let idx = read_uleb128(instrs, &mut ip)? as usize;
                let v = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                let slot = locals
                    .get_mut(idx)
                    .ok_or(WasmVmError::MalformedModule("undeclared local"))?;
                *slot = v;
            }
            0x41 => {
                // i32.const
                let v = read_sleb128_i32(instrs, &mut ip)?;
                stack.push(v);
            }
            0x6a => {
                // i32.add
                let b = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                let a = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                stack.push(a.wrapping_add(b));
            }
            0x6b => {
                // i32.sub
                let b = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                let a = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                stack.push(a.wrapping_sub(b));
            }
            0x6c => {
                // i32.mul
                let b = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                let a = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                stack.push(a.wrapping_mul(b));
            }
            0x71 => {
                // i32.and
                let b = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                let a = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                stack.push(a & b);
            }
            0x72 => {
                // i32.or
                let b = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                let a = stack.pop().ok_or(WasmVmError::StackUnderflow)?;
                stack.push(a | b);
            }
            _ => return Err(WasmVmError::MalformedModule("unsupported opcode")),
        }
    }

    Err(WasmVmError::MalformedModule("missing function end"))
}

#[derive(Debug, Clone)]
struct CompiledPluginEntry {
    descriptor: TenantPluginDescriptor,
    wasm_binary: Vec<u8>,
}

/// Demo host for built-in, import-free WebAssembly scoring modules.
/// Uses a limited MVP interpreter, not a WASI 0.2 Component Model runtime.
#[derive(Debug, Clone)]
pub struct WasmPluginSandbox {
    registered: Vec<TenantPluginDescriptor>,
    compiled_modules: Vec<CompiledPluginEntry>,
}

impl Default for WasmPluginSandbox {
    fn default() -> Self {
        Self::new()
    }
}

impl WasmPluginSandbox {
    pub fn new() -> Self {
        let build_entry = |name: &str, ver: &str, match_bp: i32, fallback_bp: i32, desc: &str| {
            let wasm_binary = build_conditional_plugin_wasm(match_bp, fallback_bp);
            let mut h = Sha256::new();
            h.update(&wasm_binary);
            let sha256_digest = hex::encode(h.finalize());
            let descriptor = TenantPluginDescriptor {
                plugin_name: name.into(),
                version: ver.into(),
                wit_world: "staffmatch:extensibility/tenant-scoring-plugin@1.0.0".into(),
                sha256_digest,
                wasm_size_bytes: wasm_binary.len(),
                fuel_budget: DEFAULT_FUEL_BUDGET,
                max_memory_mb: DEFAULT_MEMORY_LIMIT_MB,
                description_ja: desc.into(),
            };
            CompiledPluginEntry {
                descriptor,
                wasm_binary,
            }
        };

        let entries = vec![
            build_entry(
                "it-cloud-cert-accelerator",
                "1.2.0",
                950,
                150,
                "資格欄のAzure・Architect・Rust記載とIT職種に基づくデモ補正 (.wasm バイナリ実行)",
            ),
            build_entry(
                "nursing-night-shift-bonus",
                "1.1.0",
                1200,
                0,
                "資格欄の看護・救急関連記載と看護職種に基づくデモ加点 (.wasm バイナリ実行)",
            ),
            build_entry(
                "manufacturing-forklift-safety",
                "1.0.5",
                450,
                0,
                "フォークリフト職種と資格欄の技能講習修了記載に基づくデモ加点 (.wasm バイナリ実行)",
            ),
        ];

        let registered = entries.iter().map(|e| e.descriptor.clone()).collect();
        Self {
            registered,
            compiled_modules: entries,
        }
    }

    pub fn list_plugins(&self) -> &[TenantPluginDescriptor] {
        &self.registered
    }

    pub fn get_wasm_binary(&self, plugin_name: &str) -> Option<&[u8]> {
        self.compiled_modules
            .iter()
            .find(|e| e.descriptor.plugin_name == plugin_name)
            .map(|e| e.wasm_binary.as_slice())
    }

    /// Evaluates a compiled `.wasm` plugin inside the fuel-metered WebAssembly VM.
    /// If fuel is exhausted or the guest traps, safely falls back to `0` (`0.0`) delta.
    pub fn evaluate_plugin(
        &self,
        plugin_name: &str,
        staff: &StaffProfile,
        job: &JobRequisition,
        simulated_raw_delta_override_bp: Option<i32>,
        simulate_fuel_exhaustion: bool,
    ) -> PluginExecutionReceipt {
        if simulate_fuel_exhaustion {
            let runaway_wasm = build_infinite_loop_wasm();
            let result = execute_wasm_scoring_module(
                &runaway_wasm,
                [1, 1, 0],
                DEFAULT_FUEL_BUDGET,
                DEFAULT_MEMORY_LIMIT_MB,
            );
            return PluginExecutionReceipt::from_execution(
                plugin_name,
                result,
                DEFAULT_FUEL_BUDGET,
                None,
                "組み込みループ試験モジュールの実行完了".into(),
            );
        }

        if let Some(override_bp) = simulated_raw_delta_override_bp {
            let custom_wasm = build_conditional_plugin_wasm(override_bp, override_bp);
            let result = execute_wasm_scoring_module(
                &custom_wasm,
                [1, 1, 0],
                DEFAULT_FUEL_BUDGET,
                DEFAULT_MEMORY_LIMIT_MB,
            );
            return PluginExecutionReceipt::from_execution(
                plugin_name,
                result,
                DEFAULT_FUEL_BUDGET,
                Some("カスタムWasmバイナリ実行".into()),
                format!(
                    "デモ用に生成したWebAssemblyモジュール ({} bytes) の出力に [-1500bp, +1500bp] クランプを適用",
                    custom_wasm.len(),
                ),
            );
        }

        let Some(entry) = self
            .compiled_modules
            .iter()
            .find(|e| e.descriptor.plugin_name == plugin_name)
        else {
            return PluginExecutionReceipt {
                plugin_name: plugin_name.to_string(),
                raw_delta_bp: None,
                clamped_delta_bp: 0,
                clamped_delta_score: 0.0,
                fuel_consumed: 0,
                fuel_budget: DEFAULT_FUEL_BUDGET,
                trapped_or_timed_out: false,
                badge_label_ja: None,
                audit_reason_ja: "未登録プラグインのため 0.0 フォールバック".into(),
            };
        };

        let (arg_qual, arg_isco, badge, reason) = match plugin_name {
            "it-cloud-cert-accelerator" => {
                let has_cloud_or_rust = staff
                    .qualifications
                    .iter()
                    .any(|q| q.contains("Azure") || q.contains("Architect") || q.contains("Rust"));
                let is_it = job.isco_code.starts_with("ISCO-25");
                let (b, r) = if has_cloud_or_rust && is_it {
                    (
                        Some("Cloud/Rust資格欄に基づくデモ加算 (+0.095)".into()),
                        "資格欄にAzure・Architect・Rustのいずれかの記載があり、求人がIT職種 (.wasm 実行)".into(),
                    )
                } else {
                    (
                        None,
                        "資格欄・職種の両条件がそろわないため既定のデモ補正 (+0.015 / .wasm 実行)"
                            .into(),
                    )
                };
                (i32::from(has_cloud_or_rust), i32::from(is_it), b, r)
            }
            "nursing-night-shift-bonus" => {
                let has_nurse = staff
                    .qualifications
                    .iter()
                    .any(|q| q.contains("看護師") || q.contains("保健師") || q.contains("救急"));
                let is_nurse_job = job.isco_code == "ISCO-2221";
                let (b, r) = if has_nurse && is_nurse_job {
                    (
                        Some("看護・救急資格欄に基づくデモ加算 (+0.120)".into()),
                        "資格欄に看護・救急関連の記載があり、求人が看護職種 (.wasm 実行)".into(),
                    )
                } else {
                    (
                        None,
                        "看護・救急のデモ加算対象外 (0.000 / .wasm 実行)".into(),
                    )
                };
                (i32::from(has_nurse), i32::from(is_nurse_job), b, r)
            }
            "manufacturing-forklift-safety" => {
                let has_training_entry = staff.qualifications.iter().any(|q| {
                    matches!(
                        q.trim(),
                        "フォークリフト運転技能講習修了" | "フォークリフト運転技能講習修了証"
                    )
                });
                let is_forklift_job = job.isco_code == "ISCO-8344";
                let (badge, reason) = if has_training_entry && is_forklift_job {
                    (
                        Some("フォークリフト技能講習のデモ加算 (+0.045)".into()),
                        "資格欄にフォークリフト運転技能講習修了の記載があり、求人が対象職種 (.wasm 実行)".into(),
                    )
                } else {
                    (
                        None,
                        "フォークリフトのデモ加算対象外 (0.000 / .wasm 実行)".into(),
                    )
                };
                (
                    i32::from(has_training_entry),
                    i32::from(is_forklift_job),
                    badge,
                    reason,
                )
            }
            _ => (0, 0, None, "未登録プラグイン".into()),
        };

        let result = execute_wasm_scoring_module(
            &entry.wasm_binary,
            [arg_qual, arg_isco, staff.desired_hourly_yen],
            entry.descriptor.fuel_budget,
            entry.descriptor.max_memory_mb,
        );
        PluginExecutionReceipt::from_execution(
            plugin_name,
            result,
            entry.descriptor.fuel_budget,
            badge,
            reason,
        )
    }
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use serde::Deserialize;
    use std::fs;
    use std::path::PathBuf;

    #[derive(Debug, Deserialize)]
    struct LeanOracleFile {
        wasm_clamp_vectors: Vec<LeanWasmVector>,
    }

    #[derive(Debug, Deserialize)]
    struct LeanWasmVector {
        raw_delta_bp: i32,
        expected_clamped_bp: i32,
    }

    #[test]
    fn lean4_oracle_wasm_clamp_vectors_match_100_percent() {
        let mut oracle_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        oracle_path.push("../../contracts/lean-oracle-vectors.json");
        let raw = fs::read_to_string(&oracle_path).expect("lean-oracle-vectors.json must exist");
        let oracle: LeanOracleFile = serde_json::from_str(&raw).expect("valid JSON");

        assert_eq!(oracle.wasm_clamp_vectors.len(), 9);
        for v in oracle.wasm_clamp_vectors {
            let actual = clamp_plugin_delta_bp(v.raw_delta_bp);
            assert_eq!(actual, v.expected_clamped_bp);
            assert!((-MAX_PLUGIN_DELTA_BP..=MAX_PLUGIN_DELTA_BP).contains(&actual));
        }

        // Additional boundary sweep across [-50_000, +50_000]
        for raw_delta in (-50_000..=50_000).step_by(250) {
            let c = clamp_plugin_delta_bp(raw_delta);
            assert!((-1500..=1500).contains(&c));
        }
    }

    #[test]
    fn real_wasm_binary_execution_and_sandbox_security_invariants() {
        let sandbox = WasmPluginSandbox::new();
        for (name, expected_bp) in [
            ("it-cloud-cert-accelerator", 950),
            ("nursing-night-shift-bonus", 1200),
            ("manufacturing-forklift-safety", 450),
        ] {
            let desc = sandbox
                .list_plugins()
                .iter()
                .find(|desc| desc.plugin_name == name)
                .expect("built-in scoring plugin must be advertised");
            let bin = sandbox
                .get_wasm_binary(name)
                .expect("compiled wasm binary must exist");
            assert!(bin.starts_with(b"\x00asm\x01\x00\x00\x00"));
            assert_eq!(bin.len(), desc.wasm_size_bytes);
            let (score, fuel) = execute_wasm_scoring_module(bin, [1, 1, 28], 50, 16).unwrap();
            assert_eq!(score, expected_bp, "{name}");
            assert!(fuel > 0);
        }

        let it_wasm = sandbox
            .get_wasm_binary("it-cloud-cert-accelerator")
            .unwrap();
        let (out_fallback, _) =
            execute_wasm_scoring_module(it_wasm, [0, 1, 28], DEFAULT_FUEL_BUDGET, 16).unwrap();
        assert_eq!(out_fallback, 150);

        // INV-WASM-01: Runaway infinite loop must trap at exact fuel_budget
        let loop_wasm = build_infinite_loop_wasm();
        let res = execute_wasm_scoring_module(&loop_wasm, [1, 1, 0], 50_000, 16);
        assert_eq!(res, Err(WasmVmError::OutOfFuel { consumed: 50_000 }));

        // INV-WASM-02: Reject any Wasm binary containing an Import section (0x02)
        let mut forbidden_wasi = Vec::from(&b"\x00asm\x01\x00\x00\x00"[..]);
        forbidden_wasi.extend_from_slice(&[0x02, 0x01, 0x00]); // Section 2 (Import)
        assert_eq!(
            execute_wasm_scoring_module(&forbidden_wasi, [0, 0, 0], 50_000, 16),
            Err(WasmVmError::ForbiddenImportSection)
        );

        // INV-WASM-03: Reject any Wasm binary requesting > 256 pages (16 MiB)
        let oversized_mem = assemble_scoring_wasm_module(&[0x41, 0x00], 512);
        assert_eq!(
            execute_wasm_scoring_module(&oversized_mem, [0, 0, 0], 50_000, 16),
            Err(WasmVmError::MemoryLimitExceeded {
                pages: 512,
                max_pages: 256
            })
        );
    }

    #[test]
    fn built_in_plugin_bonus_requires_the_requested_plugin_and_both_matches() {
        let sandbox = WasmPluginSandbox::new();
        let mut staff: StaffProfile = serde_json::from_value(serde_json::json!({
            "staff_id": "staff", "tenant_id": "tenant", "staff_code": "S-1",
            "masked_display_name": "Staff", "home_station_code": "A", "home_station_name": "A",
            "prefecture_name": "東京都", "isco_codes": [], "skill_summary": "",
            "qualifications": [], "desired_hourly_yen": 1500, "rating_score": 0.0,
            "retention_rate_6m": 0.0, "embedding_proj": [0, 0, 0, 0, 0, 0, 0, 0],
            "prior_client_ids": [], "current_tenure_days_at_client": {}, "former_direct_employer_ids": []
        }))
        .unwrap();
        let mut job: JobRequisition = serde_json::from_value(serde_json::json!({
            "job_id": "job", "tenant_id": "tenant", "client_id": "client", "client_name": "Client",
            "job_code": "J-1", "title": "Job", "isco_code": "", "isco_label_ja": "",
            "is_dispatch_permitted_job": true, "work_station_code": "B", "work_station_name": "B",
            "hourly_pay_yen": 1500, "client_charge_yen": 2000, "headcount_limit": 1,
            "expected_monthly_overtime_min": 0, "expected_annual_overtime_min": 0,
            "expected_special_months_count": 0, "expected_holiday_work_days": 0,
            "has_special_clause": false, "max_monthly_overtime_min": 0, "max_annual_overtime_min": 0,
            "max_special_months_count": 0, "max_holiday_work_days": 0, "required_qualifications": [],
            "embedding_proj": [0, 0, 0, 0, 0, 0, 0, 0], "distance_km_by_station": {}
        }))
        .unwrap();

        let it = "it-cloud-cert-accelerator";
        let nursing = "nursing-night-shift-bonus";
        let forklift = "manufacturing-forklift-safety";
        let forklift_course = "フォークリフト運転技能講習修了";
        let forklift_certificate = " フォークリフト運転技能講習修了証 ";
        let forklift_scheduled = "フォークリフト運転技能講習修了予定";
        for (plugin, qualification, occupation, raw_bp, bonus) in [
            (it, "Azure Administrator", "ISCO-2512", Some(950), true),
            (it, "Cloud Architect", "ISCO-2521", Some(950), true),
            (it, "Rust programming", "ISCO-2512", Some(950), true),
            (it, "看護師免許", "ISCO-2512", Some(150), false),
            (it, "Azure Administrator", "ISCO-2221", Some(150), false),
            (it, "看護師免許", "ISCO-2221", Some(150), false),
            (nursing, "看護師免許", "ISCO-2221", Some(1200), true),
            (nursing, "保健師免許", "ISCO-2221", Some(1200), true),
            (nursing, "救急対応研修", "ISCO-2221", Some(1200), true),
            (nursing, "医療事務研修", "ISCO-2221", Some(0), false),
            (nursing, "看護師免許", "ISCO-2222", Some(0), false),
            (forklift, forklift_course, "ISCO-8344", Some(450), true),
            (forklift, forklift_certificate, "ISCO-8344", Some(450), true),
            (forklift, forklift_scheduled, "ISCO-8344", Some(0), false),
            (forklift, forklift_course, "ISCO-8343", Some(0), false),
            ("unknown", "Azure Administrator", "ISCO-2512", None, false),
        ] {
            staff.qualifications = vec![qualification.into()];
            job.isco_code = occupation.into();
            let receipt = sandbox.evaluate_plugin(plugin, &staff, &job, None, false);
            let case = format!("{plugin} / {qualification} / {occupation}");

            assert_eq!(receipt.plugin_name, plugin, "{case}");
            assert_eq!(receipt.raw_delta_bp, raw_bp, "{case}");
            assert_eq!(receipt.clamped_delta_bp, raw_bp.unwrap_or(0), "{case}");
            assert_eq!(receipt.badge_label_ja.is_some(), bonus, "{case}");
            assert_eq!(receipt.fuel_consumed > 0, raw_bp.is_some(), "{case}");
            assert!(!receipt.trapped_or_timed_out, "{case}");
        }
    }

    #[test]
    fn assembles_and_runs_across_leb128_length_boundaries() {
        // Vary the padding to cross 127 bytes in the section and then in the body.
        for padding in 121..=124 {
            let mut instructions = vec![0x01; padding];
            instructions.extend([0x41, 42]); // i32.const 42
            let wasm = assemble_scoring_wasm_module(&instructions, 256);

            assert_eq!(
                execute_wasm_scoring_module(&wasm, [0; 3], 1_000, 16),
                Ok((42, padding as u64 + 2)),
                "padding {padding}"
            );
        }
    }

    #[test]
    fn scoring_bytecode_evaluates_an_integer_formula_with_a_hard_fuel_limit() {
        // (arg0 - arg1) * arg2 | 1
        let instructions = [0x20, 0, 0x20, 1, 0x6b, 0x20, 2, 0x6c, 0x41, 1, 0x72];
        let wasm = assemble_scoring_wasm_module(&instructions, 256);

        assert_eq!(
            execute_wasm_scoring_module(&wasm, [10, 3, 2], 8, 16),
            Ok((15, 8))
        );
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [3, 10, 2], 8, 16),
            Ok((-13, 8))
        );
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [4, 3, 3], 8, 16),
            Ok((3, 8))
        );
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [10, 3, 2], 7, 16),
            Err(WasmVmError::OutOfFuel { consumed: 7 })
        );
    }

    #[test]
    fn successful_receipt_scales_the_clamped_basis_points() {
        for (raw_bp, clamped_bp, score) in [
            (-2_000, -1_500, -0.15),
            (-37, -37, -0.0037),
            (0, 0, 0.0),
            (925, 925, 0.0925),
            (2_000, 1_500, 0.15),
        ] {
            let receipt = PluginExecutionReceipt::from_execution(
                "score-fixture",
                Ok((raw_bp, 7)),
                20,
                None,
                "scored".into(),
            );

            assert_eq!(receipt.raw_delta_bp, Some(raw_bp));
            assert_eq!(receipt.clamped_delta_bp, clamped_bp);
            assert!(
                (receipt.clamped_delta_score - score).abs() < 1e-12,
                "{raw_bp} bp: expected {score}, got {}",
                receipt.clamped_delta_score
            );
            assert_eq!(receipt.fuel_consumed, 7);
            assert!(!receipt.trapped_or_timed_out);
        }
    }

    #[test]
    fn missing_result_is_not_treated_as_a_successful_zero() {
        let no_result = assemble_scoring_wasm_module(&[0x01], 256); // nop
        let zero_result = assemble_scoring_wasm_module(&[0x41, 0], 256);

        assert_eq!(
            execute_wasm_scoring_module(&no_result, [0; 3], 8, 16),
            Err(WasmVmError::StackUnderflow)
        );
        assert_eq!(
            execute_wasm_scoring_module(&zero_result, [0; 3], 8, 16),
            Ok((0, 2))
        );
    }

    #[test]
    fn undeclared_local_cannot_supply_a_score() {
        for instructions in [&[0x20, 3][..], &[0x41, 20, 0x21, 3, 0x41, 5]] {
            let wasm = assemble_scoring_wasm_module(instructions, 256);
            assert_eq!(
                execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
                Err(WasmVmError::MalformedModule("undeclared local"))
            );
        }
    }

    #[test]
    fn truncated_scoring_artifact_returns_errors_instead_of_guessed_values() {
        let mut wasm = assemble_scoring_wasm_module(&[0x41, 7], 256);
        wasm.pop();
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
            Err(WasmVmError::MalformedModule(
                "section exceeds binary length"
            ))
        );
        wasm.push(0x01); // nop in place of the function end
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
            Err(WasmVmError::MalformedModule("missing function end"))
        );

        // The last byte is consumed as an immediate in executed or skipped code.
        for instructions in [
            &[0x41][..],
            &[0x41, 0, 0x04, 0x40, 0x41],
            &[0x41, 1, 0x04, 0x40, 0x05, 0x41],
        ] {
            let wasm = assemble_scoring_wasm_module(instructions, 256);
            assert_eq!(
                execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
                Err(WasmVmError::MalformedModule("missing function end")),
                "{instructions:x?}"
            );
        }
    }

    #[test]
    fn scoring_decoder_distinguishes_the_header_from_truncated_entries() {
        let header = b"\0asm\x01\0\0\0";
        assert_eq!(
            execute_wasm_scoring_module(&header[..7], [0; 3], 8, 16),
            Err(WasmVmError::InvalidMagicOrVersion)
        );
        assert_eq!(
            execute_wasm_scoring_module(header, [0; 3], 8, 16),
            Err(WasmVmError::ExportNotFound)
        );
        for (section, error) in [
            // One export with a name but no kind or index.
            (&[0x07, 3, 1, 1, b'x'][..], "export entry truncated"),
            // One function declares a body of one byte, but the section ends first.
            (&[0x0a, 2, 1, 1][..], "function body truncated"),
        ] {
            let mut wasm = header.to_vec();
            wasm.extend_from_slice(section);
            assert_eq!(
                execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
                Err(WasmVmError::MalformedModule(error))
            );
        }
    }

    #[test]
    fn scoring_requires_the_evaluator_export_to_reference_the_single_function() {
        let mut wasm = assemble_scoring_wasm_module(&[0x41, 7], 256);
        let export = wasm
            .windows(8)
            .position(|bytes| bytes == b"evaluate")
            .unwrap();
        wasm[export + 9] = 1; // Export points to a function other than function 0.
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
            Err(WasmVmError::MalformedModule("evaluate must be function 0"))
        );
        wasm[export + 9] = 0;
        wasm[export + 8] = 2; // Export memory 0 under the evaluator name.
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
            Err(WasmVmError::ExportNotFound)
        );
        wasm[export + 8] = 0;
        wasm[export..export + 8].copy_from_slice(b"not_eval");
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
            Err(WasmVmError::ExportNotFound)
        );
    }

    #[test]
    fn scoring_memory_declarations_require_a_valid_explicit_bound() {
        let invalid_range = assemble_scoring_wasm_module(&[0x41, 7], 0);
        assert_eq!(
            execute_wasm_scoring_module(&invalid_range, [0; 3], 8, 16),
            Err(WasmVmError::MalformedModule("memory maximum below minimum"))
        );

        let mut wasm = assemble_scoring_wasm_module(&[0x41, 7], 16);
        let memory = wasm
            .windows(6)
            .position(|bytes| bytes == [5, 4, 1, 1, 1, 16])
            .unwrap();
        wasm[memory + 4] = 16; // Both limits equal one MiB in Wasm pages.
        assert_eq!(execute_wasm_scoring_module(&wasm, [0; 3], 8, 1), Ok((7, 2)));
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 0),
            Err(WasmVmError::MemoryLimitExceeded {
                pages: 16,
                max_pages: 0
            })
        );
        wasm.splice(memory..memory + 6, [5, 3, 1, 0, 16]);
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 1),
            Err(WasmVmError::MalformedModule(
                "expected bounded 32-bit linear memory"
            ))
        );
    }

    #[test]
    fn leb128_matches_known_wasm_bytes_across_width_and_sign_boundaries() {
        for (value, bytes) in [
            (127, &[0x7f][..]),
            (128, &[0x80, 0x01]),
            (u32::MAX, &[0xff, 0xff, 0xff, 0xff, 0x0f]),
        ] {
            let mut encoded = Vec::new();
            push_uleb128(&mut encoded, value);
            assert_eq!(encoded, bytes, "unsigned {value}");
            let mut pos = 0;
            assert_eq!(read_uleb128(bytes, &mut pos), Ok(value));
            assert_eq!(pos, bytes.len());
        }

        for (value, bytes) in [
            (-65, &[0xbf, 0x7f][..]),
            (-64, &[0x40]),
            (63, &[0x3f]),
            (64, &[0xc0, 0x00]),
            (i32::MIN, &[0x80, 0x80, 0x80, 0x80, 0x78]),
            (i32::MAX, &[0xff, 0xff, 0xff, 0xff, 0x07]),
        ] {
            let mut encoded = Vec::new();
            push_sleb128_i32(&mut encoded, value);
            assert_eq!(encoded, bytes, "signed {value}");

            let mut instructions = vec![0x41]; // i32.const
            instructions.extend_from_slice(bytes);
            let wasm = assemble_scoring_wasm_module(&instructions, 256);
            assert_eq!(
                execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
                Ok((value, 2))
            );
        }
    }

    #[test]
    fn leb128_immediates_do_not_silently_truncate_at_32_bits() {
        assert_eq!(
            read_sleb128_i32(&[0x80, 0x80, 0x80, 0x80, 0x08], &mut 0),
            Err(WasmVmError::MalformedModule("sleb128 overflow"))
        );
        assert_eq!(
            read_sleb128_i32(&[0x80; 5], &mut 0),
            Err(WasmVmError::MalformedModule("sleb128 overflow"))
        );
        assert_eq!(
            read_sleb128_i32(&[0x80], &mut 0),
            Err(WasmVmError::MalformedModule("unexpected EOF in sleb128"))
        );
        assert_eq!(
            read_uleb128(&[0x80, 0x80, 0x80, 0x80, 0x10], &mut 0),
            Err(WasmVmError::MalformedModule("uleb128 overflow"))
        );
        assert_eq!(
            read_uleb128(&[0x80], &mut 0),
            Err(WasmVmError::MalformedModule("unexpected EOF in uleb128"))
        );
    }

    #[test]
    fn nested_conditional_executes_only_the_selected_arm() {
        // if arg0 { if arg1 { 11 } else { 22 } } else { if arg1 { arg2 } else { 44 } }
        let wasm = assemble_scoring_wasm_module(
            &[
                0x20, 0, 0x04, 0x7f, 0x20, 1, 0x04, 0x7f, 0x41, 11, 0x05, 0x41, 22, 0x0b, 0x05,
                0x20, 1, 0x04, 0x7f, 0x20, 2, 0x05, 0x41, 44, 0x0b, 0x0b,
            ],
            256,
        );
        for (args, expected) in [
            ([1, 1, 33], 11),
            ([1, 0, 33], 22),
            ([0, 1, 33], 33),
            ([0, 0, 33], 44),
        ] {
            let (score, _) = execute_wasm_scoring_module(&wasm, args, 16, 16).unwrap();
            assert_eq!(score, expected, "{args:?}");
        }
    }

    #[test]
    fn not_taken_void_if_and_explicit_return_use_the_earned_score() {
        // if arg0 { arg1 = 7 }; return arg1; unreachable
        let wasm = assemble_scoring_wasm_module(
            &[
                0x20, 0, 0x04, 0x40, 0x41, 7, 0x21, 1, 0x0b, 0x20, 1, 0x0f, 0x00,
            ],
            256,
        );
        for (condition, score) in [(0, 3), (1, 7)] {
            let (actual, _) = execute_wasm_scoring_module(&wasm, [condition, 3, 0], 8, 16).unwrap();
            assert_eq!(actual, score);
        }
    }

    #[test]
    fn unsupported_block_branch_is_not_mistaken_for_function_return() {
        // block { br 0 }; i32.const 7
        let wasm = assemble_scoring_wasm_module(&[0x02, 0x40, 0x0c, 0, 0x0b, 0x41, 7], 256);
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [0; 3], 8, 16),
            Err(WasmVmError::MalformedModule(
                "branch to non-loop label unsupported"
            ))
        );
    }

    #[test]
    fn loop_branch_restarts_at_its_first_instruction_and_falls_through() {
        // loop { if arg0 { arg0 = 0; br 1 } }; return arg1
        let wasm = assemble_scoring_wasm_module(
            &[
                0x03, 0x40, 0x20, 0, 0x04, 0x40, 0x41, 0, 0x21, 0, 0x0c, 1, 0x0b, 0x0b, 0x20, 1,
            ],
            256,
        );
        assert_eq!(
            execute_wasm_scoring_module(&wasm, [1, 37, 0], 11, 16),
            Ok((37, 11))
        );
    }

    #[test]
    fn wasm_trap_cannot_be_mistaken_for_a_successful_receipt() {
        let wasm = assemble_scoring_wasm_module(&[0x00], 256); // unreachable
        let outcome = execute_wasm_scoring_module(&wasm, [0; 3], 8, 16);
        assert_eq!(outcome, Err(WasmVmError::TrapUnreachable));

        let receipt = PluginExecutionReceipt::from_execution(
            "trap-fixture",
            outcome,
            8,
            Some("success".into()),
            "would be returned only on success".into(),
        );
        assert!(receipt.trapped_or_timed_out);
        assert_eq!(receipt.raw_delta_bp, None);
        assert_eq!(receipt.clamped_delta_bp, 0);
        assert!(receipt.audit_reason_ja.contains("TrapUnreachable"));
        assert_ne!(receipt.badge_label_ja.as_deref(), Some("success"));
    }

    mod proptests {
        use super::*;
        use proptest::prelude::*;

        proptest! {
            #[test]
            fn prop_wasm_delta_clamp_bounded_and_idempotent(raw_delta in any::<i32>()) {
                let clamped = clamp_plugin_delta_bp(raw_delta);
                // Theorem 5 (INV-WASM-05): -1500 <= clampPluginDeltaBp <= 1500
                prop_assert!((-MAX_PLUGIN_DELTA_BP..=MAX_PLUGIN_DELTA_BP).contains(&clamped));
                prop_assert_eq!(clamp_plugin_delta_bp(clamped), clamped);
                if (-MAX_PLUGIN_DELTA_BP..=MAX_PLUGIN_DELTA_BP).contains(&raw_delta) {
                    prop_assert_eq!(clamped, raw_delta);
                }
            }

            #[test]
            fn prop_wasm_conditional_module_roundtrips_sleb128_and_clamps(
                match_bp in -500_000i32..=500_000,
                fallback_bp in -500_000i32..=500_000,
                qual_ok in any::<bool>(),
                isco_ok in any::<bool>(),
            ) {
                let wasm = build_conditional_plugin_wasm(match_bp, fallback_bp);
                let (raw_out, fuel_used) = execute_wasm_scoring_module(
                    &wasm,
                    [i32::from(qual_ok), i32::from(isco_ok), 2500],
                    DEFAULT_FUEL_BUDGET,
                    DEFAULT_MEMORY_LIMIT_MB,
                )
                .expect("valid compiled conditional wasm module");

                let expected_raw = if qual_ok && isco_ok { match_bp } else { fallback_bp };
                prop_assert_eq!(raw_out, expected_raw);
                prop_assert!(fuel_used > 0 && fuel_used <= DEFAULT_FUEL_BUDGET);

                let clamped = clamp_plugin_delta_bp(raw_out);
                prop_assert!((-MAX_PLUGIN_DELTA_BP..=MAX_PLUGIN_DELTA_BP).contains(&clamped));
            }

            #[test]
            fn prop_arbitrary_wasm_bytes_never_panic_and_respect_fuel_bound(
                random_bytes in proptest::collection::vec(any::<u8>(), 0..256),
                arg0 in -1000i32..1000,
                arg1 in -1000i32..1000,
                arg2 in -1000i32..1000,
            ) {
                let res = execute_wasm_scoring_module(&random_bytes, [arg0, arg1, arg2], 1_000, 16);
                if let Ok((_, fuel_used)) = res {
                    prop_assert!(fuel_used <= 1_000);
                }
            }
        }
    }
}
