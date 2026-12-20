//! TALOS Orbit 单一 Rust 原生引擎入口（NDJSON / 常驻 serve 协议 + 终端 `orbit` CLI 快捷模式）

mod ai_depth;
mod insights;
mod growth;
mod projects;
mod databases;
mod mcp;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use talos_protocol::{
    now_iso8601, EngineResponse, ExecutionItemResult, ExecutionSummary, ItemStatus, PlanEffect,
    PlanItem, PlanKind, PlanPayload, ProgressEvent,
};
use talos_security::fs_guard::{ensure_private_dir, load_or_create_key, secure_read, secure_write};
use talos_security::gate::MutationGate;
use talos_security::journal::ExecutionJournal;
use talos_security::plan_store::{PlanState, PlanStore, PLAN_TTL_SECS};

static GLOBAL_CANCEL: AtomicBool = AtomicBool::new(false);
extern "C" fn handle_signal(_: libc::c_int) { GLOBAL_CANCEL.store(true, Ordering::SeqCst); }

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct UserSettings {
    custom_protected_paths: Vec<String>,
}

fn env_or_legacy(new_key: &str, legacy_key: &str) -> Result<String, std::env::VarError> {
    std::env::var(new_key).or_else(|_| std::env::var(legacy_key))
}
fn home_dir() -> PathBuf {
    env_or_legacy("TALOS_ORBIT_HOME_OVERRIDE", "TALOS_CARE_HOME_OVERRIDE")
        .or_else(|_| std::env::var("HOME"))
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("/"))
}
fn state_root() -> PathBuf {
    env_or_legacy("TALOS_ORBIT_STATE_DIR", "TALOS_CARE_STATE_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| home_dir().join("Library/Application Support/TALOS Orbit/private"))
}
fn settings_path() -> PathBuf {
    state_root().join("user-settings.json")
}
fn read_settings(path: &std::path::Path) -> Result<UserSettings, String> {
    let bytes = match secure_read(path) {
        Ok(b) => b,
        Err(talos_security::SecurityError::Io(e)) if e.kind() == io::ErrorKind::NotFound && !path.is_symlink() => return Ok(UserSettings::default()),
        Err(_) => return Err("无法安全读取保护设置，已暂停清理和去重。".into()),
    };
    let cfg: UserSettings = serde_json::from_slice(&bytes).map_err(|_| "保护设置格式异常，请恢复原设置。")?;
    if cfg.custom_protected_paths.iter().any(|p| !std::path::Path::new(p).is_absolute() || p.chars().any(char::is_control) || std::path::Path::new(p).components().any(|c|c==std::path::Component::ParentDir)) {
        return Err("保护路径不是绝对路径，已暂停操作。".into());
    }
    Ok(cfg)
}
fn protection_update(p: &Value, home: &std::path::Path, previous: &UserSettings) -> Result<UserSettings,String> {
    let values = p.get("customProtectedPaths").and_then(Value::as_array).ok_or("缺少完整的保护目录列表，原设置未修改。")?;
    if let Some(expected) = p.get("expectedPaths")
        && expected != &json!(previous.custom_protected_paths) {
        return Err("保护目录已变化，请刷新后重试。".into());
    }
    if values.is_empty() && !previous.custom_protected_paths.is_empty() && p["confirmEmpty"] != true {
        return Err("清空保护范围需要明确确认。".into());
    }
    let mut seen = HashSet::new();
    let mut paths = Vec::new();
    for value in values {
        let raw=value.as_str().ok_or("保护路径必须为字符串。")?;
        if raw.is_empty() || raw.chars().any(char::is_control) {
            return Err("不支持空路径或控制字符，原设置未修改。".into());
        }
        let path=match raw {
            "~"=>home.to_owned(),
            _=>raw.strip_prefix("~/").map_or_else(||PathBuf::from(raw),|rel|home.join(rel)),
        };
        if !path.is_absolute() || path.parent().is_none() || path.components().any(|c|c==std::path::Component::ParentDir){
            return Err("请选择绝对路径，不能选择系统根目录或使用上级跳转。".into());
        }
        // 不裁剪合法文件名的前后空格。已离线的旧路径不因移除另一项而消失。
        let resolved=if previous.custom_protected_paths.iter().any(|old|old==raw) {path}
            else {fs::canonicalize(&path).map_err(|_|"无法验证保护路径，原设置未修改。")?};
        if resolved.parent().is_none(){return Err("无法将整个系统根目录设为保护项。".into())}
        let exact=resolved.into_os_string().into_string().map_err(|_|"保护路径编码无效。")?;
        if seen.insert(exact.clone()) {paths.push(exact);}
    }
    Ok(UserSettings{custom_protected_paths:paths})
}

fn save_user_settings(p:&Value)->Result<UserSettings,String>{
    let root=ensure_private_dir(&state_root()).map_err(|e|e.to_string())?;
    let _lock=talos_security::fs_guard::state_lock(&root.join("settings.lock"),false).map_err(|e|e.to_string())?;
    let previous=read_settings(&settings_path())?;
    let cfg=protection_update(p,&home_dir(),&previous)?;
    let body=serde_json::to_vec_pretty(&cfg).map_err(|e|e.to_string())?;
    secure_write(&root.join("user-settings.json"),&body).map_err(|e|e.to_string())?;
    Ok(cfg)
}
fn str_array(v: &Value, key: &str) -> Vec<String> {
    v.get(key).and_then(|a| a.as_array()).into_iter().flatten().filter_map(|s| s.as_str().map(String::from)).collect()
}
fn open_sec() -> Result<(PlanStore, MutationGate, PathBuf, Vec<u8>), String> {
    let root = ensure_private_dir(&state_root()).map_err(|e| e.to_string())?;
    let key = load_or_create_key(&root.join("hmac.key")).map_err(|e| e.to_string())?;
    Ok((
        PlanStore::new(root.join("plans"), key.clone()).map_err(|e| e.to_string())?,
        MutationGate::new(root.join("gate")).map_err(|e| e.to_string())?,
        ensure_private_dir(&root.join("journals")).map_err(|e| e.to_string())?,
        key,
    ))
}

fn install_signal_handlers() {
    unsafe {
        let mut sa: libc::sigaction = std::mem::zeroed();
        sa.sa_sigaction = handle_signal as *const () as libc::sighandler_t;
        libc::sigemptyset(&mut sa.sa_mask);
        // 明确不设置 SA_RESTART，确保阻塞读 stdin 的 serve / mcp 收到信号后能被 EINTR 打断退出
        sa.sa_flags = 0;
        libc::sigaction(libc::SIGTERM, &sa, std::ptr::null_mut());
        libc::sigaction(libc::SIGINT, &sa, std::ptr::null_mut());
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let invoked_as_orbit = args
        .first()
        .and_then(|a| std::path::Path::new(a).file_name())
        .and_then(|n| n.to_str())
        .is_some_and(|n| n == "orbit");

    let op = args.get(1).cloned().unwrap_or_else(|| if invoked_as_orbit { "--help".into() } else { "ping".into() });
    let want_json = args.iter().any(|a| a == "--json");
    let want_human = args.iter().any(|a| a == "--human") || (invoked_as_orbit && !want_json);

    if matches!(op.as_str(), "-h" | "--help" | "help") {
        print_cli_help();
        return;
    }
    if matches!(op.as_str(), "-v" | "--version" | "version") {
        println!("TALOS Orbit {} ({})", env!("CARGO_PKG_VERSION"), std::env::consts::ARCH);
        return;
    }

    let cancel = Arc::new(AtomicBool::new(false));
    let needs_signal_bridge = matches!(
        op.as_str(),
        "growth-scan" | "ai-depth" | "projects-audit" | "backup-audit" | "duplicates-plan" | "serve" | "mcp" | "watch-status" | "disk-scan" | "artifacts-plan" | "clean-plan" | "orphans-plan"
            | "ai-assets-audit" | "updates-plan" | "execute" | "clean" | "orphans" | "ai-audit"
    );
    if needs_signal_bridge {
        install_signal_handlers();
        let cm = Arc::clone(&cancel);
        std::thread::spawn(move || loop {
            if GLOBAL_CANCEL.load(Ordering::SeqCst) { cm.store(true, Ordering::SeqCst); break; }
            std::thread::sleep(Duration::from_millis(20));
        });
    }

    if op == "mcp" {
        mcp::run_stdio_server(&cancel);
        return;
    }

    if op == "serve" {
        // 常驻 JSON-RPC NDJSON 守护模式：复用内核 StatusSampler 与 rayon 线程池，消除 fork/exec 与 AMFI 开销
        let mut sampler = talos_monitor::StatusSampler::new();
        let mut first_status = true;
        let stdin = io::stdin();
        let mut reader = stdin.lock();
        while !cancel.load(Ordering::SeqCst) {
            let line = match read_bounded_line(&mut reader, MAX_REQUEST_LINE_BYTES) {
                BoundedLine::Eof => break,
                BoundedLine::TooLong => {
                    let e = EngineResponse::failure("request", None, "BAD_REQUEST", "请求超出大小上限。", false);
                    if writeln!(io::stdout().lock(), "{}", serde_json::to_string(&e).unwrap()).is_err() { break }
                    continue
                }
                BoundedLine::InvalidUtf8 => {
                    let e = EngineResponse::failure("request", None, "BAD_REQUEST", "请求编码无效，须为 UTF-8。", false);
                    if writeln!(io::stdout().lock(), "{}", serde_json::to_string(&e).unwrap()).is_err() { break }
                    continue
                }
                BoundedLine::Line(s) => s,
            };
            let trimmed = line.trim();
            if trimmed.is_empty() { continue; }
            let req: Value = match serde_json::from_str(trimmed) {
                Ok(Value::Object(fields)) => Value::Object(fields),
                _ => {
                    let e=EngineResponse::failure("request",None,"BAD_REQUEST","请求格式无效。",false);
                    if writeln!(io::stdout().lock(),"{}",serde_json::to_string(&e).unwrap()).is_err(){break}
                    continue
                }
            };
            let req_op = req.get("operation").and_then(|v| v.as_str()).unwrap_or("ping");
            let req_id = req.get("jobId").and_then(|v| v.as_str()).unwrap_or("serve");
            let req_payload = req.get("payload").cloned().unwrap_or_else(|| json!({}));
            let resp = if req_op == "status" {
                let snap = sampler.sample(first_status);
                first_status = false;
                EngineResponse::success("status", Some(req_id.into()), json!(snap))
            } else {
                dispatch(req_op, req_id, &req_payload, &cancel)
            };
            let out_line = serde_json::to_string(&resp).unwrap();
            let mut out = io::stdout().lock();
            if writeln!(out, "{out_line}").is_err() || out.flush().is_err() { break; }
        }
        return;
    }

    if want_human && run_human_cli(&op, &args[2..], &cancel) {
        return;
    }

    // CLI 友好别名对外宣称只读（llms.txt / SKILL.md），统一走零落盘通道：
    // 不创建密钥、不写 plans/、不返回 planId / stopToken。GUI 始终使用 clean-plan 等规范操作名。
    let readonly_alias = match op.as_str() {
        "clean" => Some("clean-preview"),
        "orphans" => Some("orphans-preview"),
        "ai-audit" => Some("ai-assets-audit"),
        "ports" => Some("dev-ports"),
        "tools" => Some("dev-tools"),
        _ => None,
    };
    let skip_stdin = readonly_alias.is_some() || op == "status";
    let payload: Value = if skip_stdin || unsafe { libc::isatty(libc::STDIN_FILENO) } != 0 {
        json!({})
    } else {
        let mut s = String::new();
        let valid=io::stdin().take(4*1024*1024+1).read_to_string(&mut s).is_ok() && s.len()<=4*1024*1024;
        if valid && s.trim().is_empty(){json!({})}
        else if valid && let Ok(Value::Object(fields))=serde_json::from_str(s.trim()){ Value::Object(fields) }
        else {
            let response=EngineResponse::failure(op,None,"BAD_REQUEST","请求格式错误或超出上限。",false);
            println!("{}",serde_json::to_string(&response).unwrap());
            return
        }
    };
    let job_id = payload.get("jobId").and_then(|v| v.as_str()).map(String::from).unwrap_or_else(|| format!("job-{}", std::process::id()));

    if op == "watch-status" {
        let ms = payload.get("intervalMs").and_then(|v| v.as_u64()).unwrap_or(2000).clamp(500, 15000);
        let mut sampler = talos_monitor::StatusSampler::new();
        let mut first = true;
        while !cancel.load(Ordering::SeqCst) {
            let line = serde_json::to_string(&EngineResponse::success("watch-status", None, sampler.sample(first))).unwrap();
            first = false;
            if writeln!(io::stdout().lock(), "{line}").is_err() { break; }
            for _ in 0..(ms / 100).max(1) {
                if cancel.load(Ordering::SeqCst) { break; }
                std::thread::sleep(Duration::from_millis(100));
            }
        }
        return;
    }

    let resp = match readonly_alias {
        Some(ro) => dispatch_readonly(ro, &job_id, &cancel),
        None => dispatch(&op, &job_id, &payload, &cancel),
    };
    println!("{}", serde_json::to_string(&resp).unwrap());
}

pub(crate) const MAX_REQUEST_LINE_BYTES: usize = 4 * 1024 * 1024;

pub(crate) enum BoundedLine {
    Line(String),
    TooLong,
    InvalidUtf8,
    Eof,
}

/// 按上限读取单行 NDJSON/JSON-RPC 输入；超限时排空当前行直至换行，防止无界内存分配。
pub(crate) fn read_bounded_line(reader: &mut impl io::BufRead, limit: usize) -> BoundedLine {
    let mut buf = Vec::new();
    let mut too_long = false;
    loop {
        let avail = match reader.fill_buf() {
            Ok([]) => {
                if buf.is_empty() && !too_long {
                    return BoundedLine::Eof;
                }
                break;
            }
            Ok(chunk) => chunk,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {
                if GLOBAL_CANCEL.load(Ordering::SeqCst) {
                    return BoundedLine::Eof;
                }
                continue;
            }
            Err(_) => return BoundedLine::Eof,
        };
        if let Some(pos) = avail.iter().position(|&b| b == b'\n') {
            let take = pos + 1;
            if !too_long {
                if buf.len() + pos <= limit {
                    buf.extend_from_slice(&avail[..pos]);
                } else {
                    too_long = true;
                }
            }
            reader.consume(take);
            break;
        }
        let n = avail.len();
        if !too_long {
            if buf.len() + n <= limit {
                buf.extend_from_slice(avail);
            } else {
                too_long = true;
                buf.clear();
            }
        }
        reader.consume(n);
    }
    if too_long {
        return BoundedLine::TooLong;
    }
    if buf.ends_with(b"\r") {
        buf.pop();
    }
    match String::from_utf8(buf) {
        Ok(s) => BoundedLine::Line(s),
        Err(_) => BoundedLine::InvalidUtf8,
    }
}

/// 严格零落盘只读分发（仅供 MCP 等外部只读宿主使用）：绝不创建密钥、不写入 plans/、不返回 planId 或 stopToken。
pub(crate) fn dispatch_readonly(op: &str, job_id: &str, cancel: &Arc<AtomicBool>) -> EngineResponse<Value> {
    let ok = |v: Value| EngineResponse::success(op, Some(job_id.into()), v);
    let err = |code: &str, msg: String| EngineResponse::failure(op, Some(job_id.into()), code, msg, false);
    let home = home_dir();
    let cfg = match read_settings(&settings_path()) {
        Ok(c) => c,
        Err(_) if matches!(op, "status" | "dev-ports" | "ai-depth" | "dev-tools") => UserSettings::default(),
        Err(e) => return err("PROTECTION_SETTINGS", e),
    };
    match op {
        "status" => ok(json!(talos_monitor::StatusSampler::new().sample(true))),
        "ai-assets-audit" => ok(json!(talos_cleaner::audit_ai_assets_with_protected(&home, &cfg.custom_protected_paths, cancel))),
        "ai-depth" => ok(ai_depth::scan(&home, cancel)),
        "clean-preview" => {
            let items = talos_cleaner::scan_clean_candidates_with_protected(&home, &cfg.custom_protected_paths, cancel);
            let total_bytes: u64 = items.iter().filter(|i| !i.protected).map(|i| i.bytes).sum();
            ok(json!({
                "readOnly": true,
                "items": items,
                "totalBytes": total_bytes,
                "warnings": ["严格白名单只读预览：未创建可执行计划；正式清理请在 TALOS Orbit 图形界面确认。"],
            }))
        }
        "orphans-preview" => {
            let items = talos_apps::scan_orphan_remnants(&home, &cfg.custom_protected_paths, cancel);
            let total_bytes: u64 = items.iter().filter(|i| !i.protected).map(|i| i.bytes).sum();
            ok(json!({
                "readOnly": true,
                "items": items,
                "totalBytes": total_bytes,
                "warnings": ["仅识别未匹配到已安装应用的反向域名残留（只读预览，未创建可执行计划）。"],
            }))
        }
        "dev-ports" => ok(json!({ "ports": talos_runtime::list_listening_dev_ports() })),
        "dev-tools" => ok(json!({ "tools": talos_apps::list_dev_tools(&home, cancel) })),
        other => err("UNKNOWN_OP", format!("不支持的只读操作：{other}")),
    }
}

fn dispatch(op: &str, job_id: &str, p: &Value, cancel: &Arc<AtomicBool>) -> EngineResponse<Value> {
    let ok = |v: Value| EngineResponse::success(op, Some(job_id.into()), v);
    let err = |code: &str, msg: String| EngineResponse::failure(op, Some(job_id.into()), code, msg, false);
    let home = home_dir();
    let cfg = match read_settings(&settings_path()) {
        Ok(c) => c,
        Err(_) if matches!(op, "ping" | "status" | "gate-status" | "dev-ports" | "growth-scan" | "projects-audit" | "backup-audit") => UserSettings::default(),
        Err(e) => return err("PROTECTION_SETTINGS", e),
    };

    match op {
        "ping" => ok(json!({ "engine": "talos-orbit-engine", "version": env!("CARGO_PKG_VERSION"), "arch": std::env::consts::ARCH })),
        "gate-status" => open_sec().and_then(|(_, g, _, _)| g.inspect().map_err(|e| e.to_string())).map(|s| ok(json!(s))).unwrap_or_else(|e| err("GATE_ERR", e)),
        "settings-get" => ok(json!(cfg)),
        "settings-save" => {
            match save_user_settings(p) {
                Ok(saved) => ok(json!(saved)),
                Err(e) => err("SETTINGS_SAVE", e),
            }
        }
        "status" => ok(json!(talos_monitor::StatusSampler::new().sample(true))),
        "growth-settings" => growth::preferences(&state_root()).map(|r|ok(json!(r))).unwrap_or_else(|e|err("GROWTH_SETTINGS",e)),
        "growth-save" | "growth-clear" => growth::control(&state_root(),p,op=="growth-clear").map(|r|ok(json!(r))).unwrap_or_else(|e|err("GROWTH_CONTROL",e)),
        "growth-scan" => growth::sample(&home, &state_root(), p, cancel)
            .map(ok).unwrap_or_else(|e| err("GROWTH", e)),
        "ai-depth" => ok(ai_depth::scan(&home, cancel)),
        "backup-audit" if p["standardLocations"] == true => {
            if p.get("path").is_some() || p["verifyHashes"]==true {return err("INVALID_SCOPE","常用位置仅支持元数据核查，请选择目录后再校验内容。".into())}
            ok(databases::scan(&home,&home,&json!({"standardLocations":true,"verifyHashes":false}),cancel))
        }
        "projects-audit" | "backup-audit" => {
            let root = match insights::scan_root(p) {
                Ok(root) => root, Err(e) => return err("INVALID_ROOT", e)
            };
            if op == "projects-audit" {
                ok(projects::scan(&root, cancel))
            } else {
                ok(databases::scan(&root, &home, p, cancel))
            }
        }
        "duplicates-plan" => {
            let root = match insights::scan_root(p) {
                Ok(root) => root, Err(e) => return err("INVALID_ROOT", e)
            };
            let min = p.get("minBytes").and_then(Value::as_u64).unwrap_or(1024 * 1024).max(1);
            match talos_disk::duplicates::scan_duplicates(&root.to_string_lossy(), min, &cfg.custom_protected_paths, cancel) {
                Ok(_) if cancel.load(Ordering::Relaxed) => err("CANCELLED", "已取消，未生成操作计划。".into()),
                Ok(items) => save_plan(op, job_id, PlanKind::Deduplicate, PlanEffect::Deduplicate, items,
                    vec!["保留每个文件路径，写入时自动分离。仅处理同一 APFS 卷内、内容和属性均已复核的副本。".into()], json!({"root":root})),
                Err(e) => err("DUPLICATES",e.to_string())
            }
        }
        "disk-scan" => {
            static DISK_CACHE: std::sync::OnceLock<std::sync::Mutex<Option<talos_disk::tree_cache::DiskCache>>> = std::sync::OnceLock::new();
            let path = p.get("path").and_then(|v| v.as_str()).map(String::from).unwrap_or_else(|| home.to_string_lossy().into_owned());
            let force_refresh = p.get("forceRefresh").and_then(Value::as_bool).unwrap_or(false);
            let cache_only = p.get("cacheOnly").and_then(Value::as_bool).unwrap_or(false);
            let lock = DISK_CACHE.get_or_init(|| std::sync::Mutex::new(None));
            let mut guard = lock.lock().unwrap_or_else(|e| e.into_inner());
            let cache = guard.get_or_insert_with(|| talos_disk::tree_cache::DiskCache::load(&home));
            talos_disk::tree_cache::handle_disk_scan_cached(
                &path,
                &cfg.custom_protected_paths,
                &home,
                force_refresh,
                cache_only,
                cache,
                cancel,
            )
            .map(|r| ok(json!(r)))
            .unwrap_or_else(|e| err("DISK_SCAN", e.to_string()))
        }
        "disk-trash-plan" => {
            let root = p.get("root").and_then(|v| v.as_str()).unwrap_or("");
            match talos_disk::build_disk_trash_items_with_protected(root, &str_array(p, "paths"), &cfg.custom_protected_paths) {
                Ok(items) => save_plan(op, job_id, PlanKind::DiskTrash, PlanEffect::Trash, items, vec![], json!({ "root": root })),
                Err(e) => err("DISK_PLAN", e.to_string()),
            }
        }
        "artifacts-plan" => {
            let items = talos_disk::artifacts::scan_build_artifacts_with_protected(&home, &str_array(p, "roots"), &cfg.custom_protected_paths, cancel);
            save_plan(op, job_id, PlanKind::BuildArtifacts, PlanEffect::Trash, items,
                vec!["近 7 天活跃的项目默认不勾选。含受保护文件的目录已锁定。".into()], json!({}))
        },
        "clean-plan" => save_plan(
            op, job_id, PlanKind::Clean, PlanEffect::Trash,
            talos_cleaner::scan_clean_candidates_with_protected(&home, &cfg.custom_protected_paths, cancel),
            vec!["严格白名单模式：记忆库、对话、配置、大模型权重及用户自定义保护目录受硬保护。".into()], json!({}),
        ),
        "ai-assets-audit" => ok(json!(talos_cleaner::audit_ai_assets_with_protected(&home, &cfg.custom_protected_paths, cancel))),
        "apps-list" => ok(json!({ "apps": talos_apps::list_installed_apps(&home) })),
        "orphans-plan" => save_plan(
            op, job_id, PlanKind::Orphans, PlanEffect::Trash,
            talos_apps::scan_orphan_remnants(&home, &cfg.custom_protected_paths, cancel),
            vec!["仅识别未匹配到已安装应用的反向域名残留，默认不勾选；移入废纸篓可恢复。".into()], json!({}),
        ),
        "dev-tools" => ok(json!({ "tools": talos_apps::list_dev_tools(&home, cancel) })),
        "uninstall-plan" => {
            let paths = str_array(p, "paths");
            let items = talos_apps::build_uninstall_plan_items_with_protected(&home, &paths, &talos_apps::list_installed_apps(&home), &cfg.custom_protected_paths);
            save_plan(op, job_id, PlanKind::Uninstall, PlanEffect::Trash, items, vec!["共享数据与运行中应用已自动保护。".into()], json!({}))
        }
        "updates-plan" => {
            let (items, warns) = talos_apps::scan_brew_cask_updates(cancel);
            save_plan(op, job_id, PlanKind::AppUpdate, PlanEffect::Update, items, warns, json!({}))
        }
        "startup-list" => ok(json!({ "items": talos_apps::list_user_startup_items(&home) })),
        "startup-plan" => {
            let en = p.get("enable").and_then(|v| v.as_bool()).unwrap_or(false);
            let items = talos_apps::build_startup_plan_items(&home, &str_array(p, "labels"), en);
            save_plan(op, job_id, if en { PlanKind::StartupEnable } else { PlanKind::StartupDisable }, if en { PlanEffect::EnableStartup } else { PlanEffect::DisableStartup }, items, vec![], json!({}))
        }
        "dev-ports" => match open_sec() {
            Ok((_,_,_,key))=>ok(json!({"ports":talos_runtime::list_listening_dev_ports_signed(&key)})),
            Err(e)=>err("PORT_GUARD",e),
        },
        "stop-dev-process" => {
            let pid = p["pid"].as_u64().and_then(|n|i32::try_from(n).ok()).filter(|&n|n>1);
            let Some((pid,token))=pid.zip(p["stopToken"].as_str().filter(|s|!s.is_empty())) else {
                return err("STOP_DENIED", "进程确认信息无效，请刷新。".into())
            };
            let Ok((_,gate,_,key))=open_sec() else{return err("STOP_DENIED","无法核对进程身份。".into())};
            let lease=match gate.claim("port-stop",job_id){Ok(l)=>l, Err(e)=>return err("MUTATION_BLOCKED",e.to_string())};
            let res=talos_runtime::stop_dev_process_gracefully(pid as u32,token,&key);
            if let Err(e)=lease.release(){return err("GATE_ERR",format!("{} 锁状态需复核：{e}",res.message))}
            if res.ok {ok(json!(res))}else{err("STOP_DENIED",res.message)}
        }
        "execute" => execute_plan(op, job_id, p, cancel),
        other => err("UNKNOWN_OP", format!("不支持的操作：{other}")),
    }
}

fn save_plan(op: &str, job_id: &str, kind: PlanKind, effect: PlanEffect, items: Vec<PlanItem>, warnings: Vec<String>, ctx: Value) -> EngineResponse<Value> {
    let total_bytes = items.iter().filter(|i| !i.protected).map(|i| i.bytes).sum();
    match open_sec().and_then(|(store, _, _, _)| store.save_new(kind, effect, items.clone(), ctx).map_err(|e| e.to_string())) {
        Ok(stored) => EngineResponse::success(op, Some(job_id.into()), json!(PlanPayload {
            plan_id: stored.id, kind, effect, expires_in_secs: PLAN_TTL_SECS, items, total_bytes, warnings,
        })),
        Err(e) => EngineResponse::failure(op, Some(job_id.into()), "PLAN_SAVE", e, false),
    }
}

fn execute_plan(op: &str, job_id: &str, p: &Value, cancel: &Arc<AtomicBool>) -> EngineResponse<Value> {
    let err = |code: &str, msg: String| EngineResponse::failure(op, Some(job_id.into()), code, msg, false);
    let Some(plan_id) = p.get("planId").and_then(|v| v.as_str()) else { return err("BAD_REQUEST", "缺少 planId。".into()); };
    if !p["selectedIds"].as_array().is_some_and(|xs|xs.iter().all(|x|x.as_str().is_some_and(|s|!s.is_empty()))) {
        return err("EMPTY_SELECTION","未收到有效的确认项。".into());
    }
    let selected_ids = str_array(p, "selectedIds");
    if selected_ids.is_empty() { return err("EMPTY_SELECTION", "未选择任何项目。".into()); }

    let (store, gate, journals_dir, key) = match open_sec() { Ok(c) => c, Err(e) => return err("SEC_INIT", e) };
    let lease = match gate.claim(plan_id, job_id) { Ok(l) => l, Err(e) => return err("MUTATION_BLOCKED", e.to_string()) };
    let refuse = |lease:talos_security::gate::GateLease,code:&str,msg:String| match lease.release(){
        Ok(())=>err(code,msg),Err(e)=>err("GATE_ERR",format!("{msg} 操作锁未释放：{e}")),
    };
    let mut plan = match store.load_ready(plan_id) { Ok(p) => p, Err(e) => { return refuse(lease,"INVALID_PLAN", e.to_string()); } };

    let map: HashMap<String, PlanItem> = plan.items.iter().cloned().map(|i| (i.id.clone(), i)).collect();
    if map.len() != plan.items.len() {
        return refuse(lease, "NON_UNIQUE", "操作标识重复，请重新扫描。".into());
    }
    let (mut uniq, mut targets) = (HashSet::new(), Vec::new());
    for id in &selected_ids {
        if !uniq.insert(id.clone()) { continue; }
        match map.get(id) { Some(it) => targets.push(it.clone()), None => { return refuse(lease,"UNKNOWN_ITEM_ID", format!("确认项 {id} 不在原计划内。")); } }
    }

    if targets.iter().any(|it| it.protected) {
        return refuse(lease,"PROTECTED", "所选项目含受保护的数据，请重新扫描。".into());
    }
    // 防止旧计划或交叉选中父子目录造成重复执行。
    let paths: HashSet<_> = targets.iter().filter_map(|it| it.path.as_deref().map(std::path::Path::new)).collect();
    if targets.iter().filter(|it| it.path.is_some()).count() != paths.len() ||
        paths.iter().any(|path| path.ancestors().skip(1).any(|a| paths.contains(a))) {
        return refuse(lease,"OVERLAP", "所选路径重叠，请重新扫描并只选一个层级。".into());
    }
    if plan.kind==PlanKind::Uninstall && let Err(e)=talos_apps::validate_uninstall_selection(&mut targets) {
        return refuse(lease,"UNINSTALL_GROUP",e);
    }
    plan.state = PlanState::Running;
    if let Err(e) = store.write_plan(&plan) { return refuse(lease,"PLAN_CLAIM", e.to_string()); }
    let mut journal = match ExecutionJournal::create(&journals_dir, key, plan_id, &selected_ids, job_id) {
        Ok(j) => j, Err(e) => { return refuse(lease,"JOURNAL_INIT", e.to_string()); }
    };

    #[cfg(any(test, feature = "sandbox-trash"))]
    let sandbox_trash = env_or_legacy("TALOS_ORBIT_SANDBOX_TRASH", "TALOS_CARE_SANDBOX_TRASH").ok().map(PathBuf::from);
    #[cfg(not(any(test, feature = "sandbox-trash")))]
    let sandbox_trash: Option<PathBuf> = None;
    let (total, mut seq, mut results, mut was_cancelled) = (targets.len() as u64, 0u64, Vec::with_capacity(targets.len()), false);

    let mut settled = true;
    let mut problems = Vec::new();
    for (idx, item) in targets.iter().enumerate() {
        if cancel.load(Ordering::SeqCst) {
            was_cancelled = true;
            let rem: Vec<_> = targets[idx..].iter().map(|r| ExecutionItemResult {
                id: r.id.clone(), title: r.title.clone(), status: ItemStatus::Cancelled, bytes: 0, message: "操作已取消。".into(),
            }).collect();
            if let Err(e)=journal.cancelled(&rem) { problems.push(format!("取消回执未写入：{e}")); }
            results.extend(rem);
            break;
        }
        emit_progress(job_id, &mut seq, idx as u64, total, Some(item.title.clone()));
        if let Err(e) = journal.intent(&item.id, &item.title) {
            problems.push(format!("执行意图未写入，本次操作已中止：{e}"));
            results.push(ExecutionItemResult { id: item.id.clone(), title: item.title.clone(), status: ItemStatus::Failed, bytes: 0, message: e.to_string() });
            break;
        }
        let settings = read_settings(&settings_path());
        let skip = |message:String| ExecutionItemResult { id:item.id.clone(), title:item.title.clone(), status:ItemStatus::Skipped, bytes:0, message };
        let mut res = match settings {
            Err(e) => skip(e),
            Ok(cfg) => match plan.kind {
            PlanKind::BuildArtifacts if !talos_disk::artifacts::revalidate(item, &home_dir(), &cfg.custom_protected_paths, cancel) => skip("目录内容、源码或保护规则已变化，请重新扫描。".into()),
            PlanKind::Deduplicate => talos_disk::duplicates::execute_duplicate_cancellable(item, &cfg.custom_protected_paths,cancel),
            PlanKind::Clean | PlanKind::DiskTrash | PlanKind::BuildArtifacts | PlanKind::Orphans => {
                talos_cleaner::execute_clean_item_with_protected(item, sandbox_trash.as_deref(), &cfg.custom_protected_paths)
            }
            PlanKind::Uninstall => talos_apps::execute_uninstall_grouped(item, sandbox_trash.as_deref(), &cfg.custom_protected_paths,&results),
            PlanKind::AppUpdate => {let (r,done)=talos_apps::execute_update_checked(item,cancel);settled=done;r},
            PlanKind::StartupEnable | PlanKind::StartupDisable => {let (r,done)=talos_apps::execute_startup_checked(item,cancel);settled=done;r},
            }
        };
        if plan.effect == PlanEffect::Trash && res.status == ItemStatus::Success
            && let Some(ref path) = item.path {
                if std::fs::symlink_metadata(path).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound) {
                    res.message.push_str(" 已复核原路径。");
                } else {
                    res.status = ItemStatus::Partial;
                    res.bytes = 0;
                    res.message = "未能验证原路径已经移出，请在 Finder 中复核。".into();
                }
        }
        if !settled {
            res.status=ItemStatus::Partial;
            res.message.push_str(" 子任务尚未确认退出，已锁定修改，须复核后再操作。");
        }
        if let Err(e)=journal.result(&res){ problems.push(format!("执行回执写入失败：{e}")); }
        let interrupted = res.status==ItemStatus::Partial || res.status==ItemStatus::Cancelled;
        results.push(res);
        if interrupted || !problems.is_empty() || !settled {break;}
        emit_progress(job_id, &mut seq, (idx + 1) as u64, total, Some(item.title.clone()));
    }

    if results.len()<targets.len() {
        let rest: Vec<_>=targets[results.len()..].iter().map(|r|ExecutionItemResult{
            id:r.id.clone(),title:r.title.clone(),status:ItemStatus::Cancelled,bytes:0,message:"上一步未完成，未继续操作。".into()
        }).collect();
        if let Err(e)=journal.cancelled(&rest) {problems.push(format!("未执行清单写入失败：{e}"));}
        results.extend(rest);
    }
    if !settled || results.iter().any(|r|matches!(r.status,ItemStatus::Partial|ItemStatus::Failed)) || !problems.is_empty(){plan.state=PlanState::Failed;}
    else if was_cancelled || results.iter().any(|r|r.status==ItemStatus::Cancelled){plan.state=PlanState::Cancelled;}
    else {plan.state=PlanState::Completed;}
    plan.results = results.clone();
    if let Err(e)=store.write_plan(&plan) { problems.push(format!("最终计划未能落盘，切勿重试：{e}")); }
    if settled && let Err(e)=lease.release(){problems.push(format!("修改锁未正常释放：{e}"));}
    if !problems.is_empty() {
        results.push(ExecutionItemResult{id:"orbit-reconciliation".into(),title:"操作记录需复核".into(),
            status:ItemStatus::Partial,bytes:0,message:problems.join(" ")});
    }
    let count = |st: ItemStatus| results.iter().filter(|r| r.status == st).count();
    let (succeeded, failed) = (count(ItemStatus::Success), count(ItemStatus::Failed));
    EngineResponse::success(op, Some(job_id.into()), json!(ExecutionSummary {
        plan_id: plan.id, kind: plan.kind,
        reclaimed_bytes: results.iter().filter(|r| r.status == ItemStatus::Success).map(|r| r.bytes).sum(),
        succeeded, skipped: count(ItemStatus::Skipped), failed, cancelled: count(ItemStatus::Cancelled), partial: count(ItemStatus::Partial),
        results, journal_path: journal.path().to_string_lossy().into_owned(), replay_allowed: false,
    }))
}

fn emit_progress(job_id: &str, seq: &mut u64, completed: u64, total: u64, title: Option<String>) {
    *seq += 1;
    let ev = ProgressEvent { event_type: "progress".into(), job_id: job_id.into(), sequence: *seq, phase: "executing".into(), completed, total, current_title: title, message: None, timestamp: now_iso8601() };
    if let Ok(line) = serde_json::to_string(&ev) { let _ = writeln!(io::stderr().lock(), "{line}"); }
}

fn fmt_bytes(b: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut val = b as f64;
    let mut idx = 0usize;
    while val >= 1024.0 && idx < UNITS.len() - 1 {
        val /= 1024.0;
        idx += 1;
    }
    if idx == 0 { format!("{b} B") } else { format!("{val:.1} {}", UNITS[idx]) }
}

fn print_cli_help() {
    println!(
        "TALOS Orbit {} — AI 时代开发者专属原生 Mac 管家 CLI\n\n\
        用法:\n  orbit <命令> [选项]\n\n\
        常用命令:\n  \
          status               实时硬件负载、内存、磁盘与电池健康摘要\n  \
          clean [--dry-run]    扫描可安全释放的 AI / 开发者 / 系统缓存（默认只读预览）\n  \
          orphans [--dry-run]  扫描已卸载应用的孤立残留（默认只读预览）\n  \
          ai-audit             AI 资产体检（受保护模型权重/记忆库 vs 可清理缓存）\n  \
          growth-scan / ai-depth / projects-audit / backup-audit / duplicates-plan  存储体检（JSON）\n  \
          ports                探测本地开发 / Agent / MCP 监听端口\n  \
          tools                并行探测 15 项编程工具版本与管理来源\n  \
          mcp                  启动只读 MCP (Model Context Protocol) stdio 服务\n\n\
        全局选项:\n  \
          --json               输出标准 NDJSON 机器可读结果\n  \
          --human              以人类可读表格输出\n  \
          -v, --version        查看版本号\n  \
          -h, --help           显示此帮助\n\n\
        安全声明：所有 CLI 扫描默认只读；正式清理请通过 TALOS Orbit 图形界面确认签名计划，清理移入废纸篓，去重使用 APFS 独立克隆。",
        env!("CARGO_PKG_VERSION")
    );
}

fn run_human_cli(op: &str, _extra: &[String], cancel: &Arc<AtomicBool>) -> bool {
    let home = home_dir();
    let cfg = match read_settings(&settings_path()) {
        Ok(c) => c,
        Err(_) if matches!(op, "status" | "ports" | "dev-ports" | "tools" | "dev-tools") => UserSettings::default(),
        Err(e) => {
            eprintln!("{e}");
            return true;
        }
    };
    match op {
        "status" => {
            let s = talos_monitor::StatusSampler::new().sample(true);
            println!("TALOS Orbit {} · {} ({})", env!("CARGO_PKG_VERSION"), s.host_name, s.os_version);
            println!("  CPU   : {:.1}% ({} 核 · 负载 {:.2} / {:.2} / {:.2})", s.cpu.usage_percent, s.cpu.logical_cores, s.cpu.load_avg_1m, s.cpu.load_avg_5m, s.cpu.load_avg_15m);
            println!("  内存  : {} / {} ({:.1}%)", fmt_bytes(s.memory.used_bytes), fmt_bytes(s.memory.total_bytes), s.memory.usage_percent);
            println!("  磁盘  : {} 可用 / {} 总量 ({:.1}% 已用)", fmt_bytes(s.disk.available_bytes), fmt_bytes(s.disk.total_bytes), s.disk.usage_percent);
            if s.battery.present {
                println!(
                    "  电池  : {:.0}% · 健康 {:.1}% · 循环 {} 次",
                    s.battery.level_percent.unwrap_or(0.0),
                    s.battery.health_percent.unwrap_or(0.0),
                    s.battery.cycle_count.unwrap_or(0)
                );
            }
            true
        }
        "clean" | "clean-plan" => {
            let items = talos_cleaner::scan_clean_candidates_with_protected(&home, &cfg.custom_protected_paths, cancel);
            let total: u64 = items.iter().filter(|i| !i.protected).map(|i| i.bytes).sum();
            println!("TALOS Orbit 空间清理预览（只读 · 严守 AI 资产黑名单）");
            println!("共发现 {} 项，可安全释放 {}（前 15 项）：", items.len(), fmt_bytes(total));
            for item in items.iter().take(15) {
                println!("  {:>9}  [{}] {}", fmt_bytes(item.bytes), item.category, item.title);
            }
            if items.len() > 15 {
                println!("  ... 另有 {} 项，可打开 TALOS Orbit 图形界面查看并确认清理。", items.len() - 15);
            }
            true
        }
        "orphans" | "orphans-plan" => {
            let items = talos_apps::scan_orphan_remnants(&home, &cfg.custom_protected_paths, cancel);
            let total: u64 = items.iter().filter(|i| !i.protected).map(|i| i.bytes).sum();
            println!("TALOS Orbit 孤立残留扫描预览（只读）");
            println!("共发现 {} 项孤立残留，未受保护部分合计 {}：", items.len(), fmt_bytes(total));
            for item in items.iter().take(15) {
                println!("  {:>9}  [{}] {}", fmt_bytes(item.bytes), item.category, item.title);
            }
            true
        }
        "ai-audit" | "ai-assets-audit" => {
            let report = talos_cleaner::audit_ai_assets_with_protected(&home, &cfg.custom_protected_paths, cancel);
            println!("TALOS Orbit AI 资产体检报告");
            println!("  永久受保护资产 : {}", fmt_bytes(report.protected_bytes));
            println!("  可安全清理缓存 : {}", fmt_bytes(report.cleanable_bytes));
            println!("  AI 资产总占用  : {}\n", fmt_bytes(report.total_bytes));
            for item in &report.items {
                let tag = if item.protected { "🔒 保护" } else { "🫧 可清" };
                println!("  {} {:>9}  {:<22}  {}", tag, fmt_bytes(item.bytes), item.name, item.path);
            }
            true
        }
        "ports" | "dev-ports" => {
            let ports = talos_runtime::list_listening_dev_ports();
            println!("TALOS Orbit 本地监听端口雷达（共 {} 项）：", ports.len());
            for p in &ports {
                let ctl = if p.manageable { "可停" } else { "保护" };
                println!("  :{:<5}  [{}] {:<14}  PID {:<6}  {:>8}  {}", p.port, ctl, p.category, p.pid, fmt_bytes(p.memory_bytes), p.process_name);
            }
            true
        }
        "tools" | "dev-tools" => {
            let tools = talos_apps::list_dev_tools(&home, cancel);
            println!("TALOS Orbit 开发工具探测（共 {} 项）：", tools.len());
            for t in &tools {
                println!("  {:<14}  v{:<14}  [{}] {}", t.name, t.version, t.manager, t.path);
            }
            true
        }
        _ => false,
    }
}

#[cfg(test)]
mod policy_tests {
    use super::*;
    #[test]
    fn invalid_path_arrays_never_remove_silent_protection(){
        let t=tempfile::tempdir().unwrap();
        let data=t.path().join("sample ");
        fs::create_dir(&data).unwrap();
        let current=UserSettings{custom_protected_paths:vec!["/sample".into()]};
        for bad in [json!({}),json!({"customProtectedPaths":42}),json!({"customProtectedPaths":[null]}),json!({"customProtectedPaths":[]}),json!({"customProtectedPaths":["/"]}),json!({"customProtectedPaths":[data,""]}),json!({"customProtectedPaths":["/example"],"expectedPaths":[]})]{
            assert!(protection_update(&bad,t.path(),&current).is_err());
        }
        let ok=protection_update(&json!({"customProtectedPaths":[data]}),t.path(),&current).unwrap();
        assert!(ok.custom_protected_paths[0].ends_with("sample "));
        assert!(protection_update(&json!({"customProtectedPaths":[],"confirmEmpty":true}),t.path(),&current).unwrap().custom_protected_paths.is_empty());
    }
    #[test]
    fn damaged_settings_do_not_disable_protection() {
        let dir=tempfile::tempdir().unwrap();
        let p=dir.path().join("private/settings.json");
        assert!(read_settings(&p).unwrap().custom_protected_paths.is_empty());
        secure_write(&p, b"{}").unwrap();
        assert!(read_settings(&p).is_err());
        secure_write(&p, br#"{"customProtectedPaths":["/example"]}"#).unwrap();
        assert_eq!(read_settings(&p).unwrap().custom_protected_paths,["/example"]);
    }
}
