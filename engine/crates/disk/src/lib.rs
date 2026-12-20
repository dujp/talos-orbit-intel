//! 目录扫描按卷记账。跨一级子目录的硬链接、克隆块统一归并。
pub mod artifacts;
pub mod duplicates;
pub mod tree_cache;
pub use talos_security::space;

use jwalk::WalkDir;
use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use talos_protocol::PlanItem;
use talos_security::fs_guard::{canonical_no_symlink, capture_snapshot};
use talos_security::{SecurityError, protection};

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DiskEntry {
    pub id: String,
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub bytes: u64,
    pub file_count: u64,
    pub percent_of_parent: f32,
    pub protected: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub protected_reason: Option<String>,
    pub permission_gaps: u64,
    pub logical_bytes: u64,
    pub allocated_bytes: u64,
    pub exclusive_bytes: u64,
    pub shared_bytes: u64,
    pub unknown_bytes: u64,
    pub hard_link_duplicates: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DiskScanResult {
    pub root_path: String,
    pub total_bytes: u64,
    pub total_files: u64,
    pub permission_gaps: u64,
    pub gap_samples: Vec<String>,
    pub accounting_note: String,
    pub entries: Vec<DiskEntry>,
    pub cancelled: bool,
    pub total_logical_bytes: u64,
    pub total_allocated_bytes: u64,
    pub total_exclusive_bytes: u64,
    pub total_shared_bytes: u64,
    pub total_unknown_bytes: u64,
    pub hard_link_duplicates: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scanned_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_cache: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_miss: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub missing_on_disk: Option<bool>,
}

pub(crate) fn user_home() -> PathBuf {
    [
        "TALOS_ORBIT_HOME_OVERRIDE",
        "TALOS_CARE_HOME_OVERRIDE",
        "HOME",
    ]
    .iter()
    .find_map(std::env::var_os)
    .map(PathBuf::from)
    .unwrap_or_default()
}

/// 为同一次、同一卷的遍历共享计量状态。多条根路径按固定顺序送入。
#[derive(Default)]
pub struct Ledger {
    links: HashSet<u64>,
    // 同卷同一克隆族内共享块可能仅部分重叠，以最大共享片段估算。
    families: HashMap<u64, u64>,
}
impl Ledger {
    /// 返回本文件应计入总量的新增字节，不代表删除该文件能释放的空间。
    pub fn account_file(&mut self, path: &Path, meta: &fs::Metadata) -> u64 {
        let a = space::allocation(path, meta);
        if meta.nlink() == 1 && a.exclusive.is_none_or(|n| n == a.allocated) {
            return a.allocated;
        }
        let mut entry = DiskEntry::default();
        self.charge(&mut entry, meta.ino(), meta.nlink() > 1, a);
        entry.bytes
    }

    fn charge(&mut self, entry: &mut DiskEntry, inode: u64, hardlink: bool, a: space::Allocation) {
        if hardlink && !self.links.insert(inode) {
            entry.hard_link_duplicates += 1;
            return;
        }
        entry.file_count += 1;
        entry.logical_bytes += a.logical;
        entry.allocated_bytes += a.allocated;
        let mut amount = a.allocated;
        if let Some(private) = a.exclusive {
            entry.exclusive_bytes += private;
            let shared = a.allocated - private;
            entry.shared_bytes += shared;
            if shared > 0
                && let Some(id) = a.clone_id
            {
                let prev = self.families.entry(id).or_default();
                amount = private + shared.saturating_sub(*prev);
                *prev = (*prev).max(shared);
            }
        } else {
            entry.unknown_bytes += a.allocated;
        }
        entry.bytes += amount;
    }
}

#[derive(Default)]
struct Partial {
    entry: DiskEntry,
    linked: Vec<(u64, bool, space::Allocation)>,
}
impl Partial {
    fn count(&mut self, path: &Path, m: &fs::Metadata) {
        let info = space::allocation(path, m);
        if m.nlink() > 1 || info.exclusive.is_some_and(|n| n < info.allocated) {
            self.linked.push((m.ino(), m.nlink() > 1, info));
        } else {
            self.entry.file_count += 1;
            self.entry.logical_bytes += info.logical;
            self.entry.allocated_bytes += info.allocated;
            self.entry.bytes += info.allocated;
            if let Some(n) = info.exclusive {
                self.entry.exclusive_bytes += n
            } else {
                self.entry.unknown_bytes += info.allocated
            }
        }
    }
    fn finish(mut self, ledger: &mut Ledger) -> DiskEntry {
        for (ino, hardlink, a) in self.linked {
            ledger.charge(&mut self.entry, ino, hardlink, a);
        }
        self.entry
    }
}

fn measure(
    path: &Path,
    root_dev: u64,
    home: &Path,
    custom: &[String],
    cancel: &AtomicBool,
) -> Option<Partial> {
    if protection::no_scan(path) {return None}
    let text = path.to_string_lossy().into_owned();
    let meta = fs::symlink_metadata(path).ok()?;
    if meta.dev() != root_dev {
        return None;
    }
    let mut reason = trash_protection(path, Path::new(""), Some(home))
        .1
        .or_else(|| protection::reason(path, home, custom));
    if path.to_str().is_none() {
        reason = Some("路径编码无法安全识别。".into());
    }
    let mut p = Partial::default();
    p.entry.path = text.clone();
    p.entry.id = text;
    p.entry.name = path.file_name()?.to_string_lossy().into_owned();
    p.entry.is_dir = meta.is_dir();
    if meta.is_dir() {
        let walker = WalkDir::new(path)
            .skip_hidden(false)
            .follow_links(false)
            .parallelism(jwalk::Parallelism::Serial)
            .process_read_dir(move |_, _, _, children| {
                for entry in children.iter_mut().flatten() {
                    if entry.file_type.is_dir()
                        && (protection::no_scan_name(&entry.file_name) || entry.metadata().is_ok_and(|m| m.dev() != root_dev))
                    {
                        entry.read_children_path = None;
                    }
                }
            });
        for next in walker {
            if cancel.load(Ordering::Relaxed) {
                break;
            }
            let Ok(e) = next else {
                p.entry.permission_gaps += 1;
                continue;
            };
            if protection::no_scan_name(e.file_name()) {
                p.entry.permission_gaps+=1;
                reason=Some("含未扫描的私密项目，已阻止移除。".into());
                continue;
            }
            let file = e.path();
            if reason.is_none() && protection::is_protected_entry(&file) {
                reason = Some("目录内含受保护文件，请进入下一级查看。".into());
            }
            match e.metadata() {
                Ok(m) if m.dev() == root_dev && m.is_file() => p.count(&file, &m),
                Err(_) => p.entry.permission_gaps += 1,
                _ => {}
            }
        }
    } else if meta.is_file() || meta.is_symlink() {
        p.count(path, &meta);
    } else {
        reason = Some("不支持操作特殊文件。".into());
    }
    if p.entry.permission_gaps > 0 {
        reason = Some("扫描不完整，已禁止移除。".into());
    }
    p.entry.protected = reason.is_some();
    p.entry.protected_reason = reason;
    Some(p)
}

pub fn scan_directory(
    path: &str,
    cancelled: &Arc<AtomicBool>,
) -> Result<DiskScanResult, SecurityError> {
    scan_directory_with_protected(path, &[], cancelled)
}

pub fn scan_directory_with_protected(
    raw_path: &str,
    custom: &[String],
    cancelled: &Arc<AtomicBool>,
) -> Result<DiskScanResult, SecurityError> {
    if protection::no_scan(Path::new(raw_path)) {return Err(SecurityError::PermissionViolation("私密目录不可扫描。".into()))}
    let root = canonical_no_symlink(raw_path)?;
    if protection::no_scan(&root) {return Err(SecurityError::PermissionViolation("私密目录不可扫描。".into()))}
    let m = fs::symlink_metadata(&root)?;
    if !m.is_dir() {
        return Err(SecurityError::InvalidPath(
            "磁盘分析目标必须是目录。".into(),
        ));
    }
    let home = user_home();
    let mut result = DiskScanResult {
        root_path: root.to_string_lossy().into_owned(),
        ..Default::default()
    };
    let mut children = Vec::new();
    for e in fs::read_dir(&root)? {
        if cancelled.load(Ordering::Relaxed) {
            return Ok(cancelled_res(&root));
        }
        match e {
            Ok(child) if protection::no_scan_name(&child.file_name()) => result.permission_gaps+=1,
            Ok(child) => children.push(child.path()),
            Err(_) => result.permission_gaps += 1,
        }
    }
    children.sort();
    let total_children = children.len() as u64;
    let done_children = std::sync::atomic::AtomicUsize::new(0);
    let parts: Vec<_> = children
        .par_iter()
        .map(|child| {
            let res = if cancelled.load(Ordering::Relaxed) {
                None
            } else {
                measure(child, m.dev(), &home, custom, cancelled)
            };
            let seq = done_children.fetch_add(1, Ordering::Relaxed) as u64 + 1;
            if !cancelled.load(Ordering::Relaxed) {
                let name = child
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default();
                let ev = json!({
                    "type": "progress",
                    "jobId": "disk-scan",
                    "phase": "scan",
                    "timestamp": talos_protocol::now_iso8601(),
                    "sequence": seq,
                    "completed": seq,
                    "total": total_children,
                    "currentTitle": name,
                    "message": format!("正在扫描目录 ({}/{}): {}", seq, total_children, name),
                });
                eprintln!("{}", ev);
            }
            res
        })
        .collect();
    if cancelled.load(Ordering::Relaxed) {
        return Ok(cancelled_res(&root));
    }
    let mut ledger = Ledger::default();
    for (path, part) in children.into_iter().zip(parts) {
        let Some(part) = part else {
            if fs::symlink_metadata(&path).is_err() {
                result.permission_gaps += 1;
            }
            continue;
        };
        let e = part.finish(&mut ledger);
        result.permission_gaps += e.permission_gaps;
        if e.permission_gaps > 0 && result.gap_samples.len() < 5 {
            result.gap_samples.push(e.path.clone());
        }
        result.total_bytes += e.bytes;
        result.total_logical_bytes += e.logical_bytes;
        result.total_allocated_bytes += e.allocated_bytes;
        result.total_exclusive_bytes += e.exclusive_bytes;
        result.total_unknown_bytes += e.unknown_bytes;
        result.hard_link_duplicates += e.hard_link_duplicates;
        result.total_files += e.file_count;
        result.entries.push(e);
    }
    result.total_shared_bytes = result
        .total_bytes
        .saturating_sub(result.total_exclusive_bytes + result.total_unknown_bytes);
    result
        .entries
        .sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.name.cmp(&b.name)));
    for e in &mut result.entries {
        if result.total_bytes > 0 {
            e.percent_of_parent =
                (e.bytes as f64 / result.total_bytes as f64 * 1000.).round() as f32 / 10.;
        }
    }
    result.accounting_note="硬链接跨目录计一次。APFS 同族共享块按最大共享量估算并归入首个路径；部分共享时存在误差。独占量不等于清理承诺，未知卷按分配量估算。".into();
    Ok(result)
}
fn cancelled_res(root: &Path) -> DiskScanResult {
    DiskScanResult {
        root_path: root.to_string_lossy().into_owned(),
        accounting_note: "扫描已取消。".into(),
        cancelled: true,
        ..Default::default()
    }
}
pub fn trash_protection(path: &Path, root: &Path, home: Option<&Path>) -> (bool, Option<String>) {
    const SYSTEM: &[&str] = &[
        "/",
        "/System",
        "/usr",
        "/bin",
        "/sbin",
        "/private",
        "/Library",
        "/Applications",
        "/Users",
        "/Volumes",
        "/dev",
        "/etc",
        "/var",
    ];
    let reason = if path == root || SYSTEM.contains(&path.to_string_lossy().as_ref()) {
        Some("当前根目录和系统核心目录不可移除。".into())
    } else if fs::symlink_metadata(path).is_ok_and(|m| m.is_symlink()) {
        Some("符号链接不可直接移除。".into())
    } else {
        protection::reason(path, home.unwrap_or(Path::new("")), &[])
    };
    (reason.is_some(), reason)
}
pub fn build_disk_trash_items(
    root: &str,
    paths: &[String],
) -> Result<Vec<PlanItem>, SecurityError> {
    build_disk_trash_items_with_protected(root, paths, &[])
}
pub fn build_disk_trash_items_with_protected(
    raw_root: &str,
    paths: &[String],
    custom: &[String],
) -> Result<Vec<PlanItem>, SecurityError> {
    if protection::no_scan(Path::new(raw_root)) || paths.iter().any(|x|protection::no_scan(Path::new(x))) {
        return Err(SecurityError::PermissionViolation("私密目录不可操作。".into()));
    }
    let root = canonical_no_symlink(raw_root)?;
    let home = user_home();
    let mut unique = Vec::new();
    for raw in paths {
        let p = canonical_no_symlink(raw)?;
        if !p.starts_with(&root) || p == root {
            return Err(SecurityError::InvalidPath(format!(
                "目标越界：{}",
                p.display()
            )));
        }
        if !unique.iter().any(|x: &PathBuf| p.starts_with(x)) {
            unique.retain(|x| !x.starts_with(&p));
            unique.push(p);
        }
    }
    let guard = AtomicBool::new(false);
    let dev = fs::metadata(&root)?.dev();
    unique.into_iter().enumerate().map(|(idx,p)|{
        let mut entry=measure(&p,dev,&home,custom,&guard).ok_or_else(||SecurityError::InvalidPath("无法访问或跨卷。".into()))?.finish(&mut Ledger::default());
        if !entry.protected && let Some(reason)=protection::tree_reason(&p,&home,custom,&guard){
            entry.protected=true;entry.protected_reason=Some(reason)
        }
        let snap=capture_snapshot(&p)?;
        let bytes=if entry.protected {0}else{entry.exclusive_bytes};
        Ok(PlanItem{
            id:format!("disk-{idx}-{}",snap.ino),title:entry.name,
            category:"磁盘文件".into(),group:Some(root.to_string_lossy().into_owned()),path:Some(entry.path),
            bytes,protected:entry.protected,selected_by_default:!entry.protected,requires_admin:false,
            reason:entry.protected_reason.or_else(||Some("移入废纸篓；预估只计独占块，不含共享或未知空间。".into())),
            snapshot:Some(snap),metadata:json!({"allocatedBytes":entry.allocated_bytes,"sharedBytes":entry.shared_bytes,"unknownBytes":entry.unknown_bytes})
        })
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;
    #[test]
    fn disk_omits_private_roots_and_prunes_descendants() {
        let t=tempdir().unwrap();
        let base=t.path().join("Folder");
        for path in [t.path().join("CONFIDENTIAL"),base.join("sanctum.ontos")] {
            fs::create_dir_all(&path).unwrap();fs::write(path.join("opaque"),[0;8192]).unwrap();
            assert!(scan_directory(path.to_str().unwrap(),&flag()).is_err());
        }
        fs::write(base.join("safe"),[1;8192]).unwrap();
        let map=scan_directory(t.path().to_str().unwrap(),&flag()).unwrap();
        assert_eq!(map.total_files,1);assert_eq!(map.entries.len(),1);
        assert!(map.entries[0].protected && map.permission_gaps>=2);
        assert!(!serde_json::to_string(&map).unwrap().contains("CONFIDENTIAL"));
    }
    fn flag() -> Arc<AtomicBool> {
        Arc::new(AtomicBool::new(false))
    }
    #[test]
    fn scan_directory_measures_nested_files_and_respects_cancel() {
        let dir = tempdir().unwrap();
        let sub = dir.path().join("alpha");
        fs::create_dir(&sub).unwrap();
        fs::write(sub.join("a.bin"), vec![1u8; 8192]).unwrap();
        fs::write(dir.path().join("b.bin"), vec![2u8; 4096]).unwrap();
        let cancel = flag();
        let res = scan_directory(dir.path().to_str().unwrap(), &cancel).unwrap();
        assert!(
            !res.cancelled
                && res.entries.len() == 2
                && res.total_files == 2
                && res.total_bytes >= 12288
                && res.entries[0].name == "alpha"
        );
        cancel.store(true, Ordering::SeqCst);
        assert!(
            scan_directory(dir.path().to_str().unwrap(), &cancel)
                .unwrap()
                .cancelled
        );
    }
    #[test]
    fn links_are_counted_once_across_siblings() {
        let d = tempdir().unwrap();
        let p = d.path();
        for sub in ["a", "b"] {
            fs::create_dir(p.join(sub)).unwrap();
        }
        let src = p.join("a/content");
        fs::write(&src, [22; 8192]).unwrap();
        fs::hard_link(&src, p.join("b/copy")).unwrap();
        fs::hard_link(&src, p.join("copy")).unwrap();
        let result = scan_directory(p.to_str().unwrap(), &flag()).unwrap();
        assert_eq!(result.hard_link_duplicates, 2);
        assert_eq!(
            result.total_bytes,
            fs::metadata(&src).unwrap().blocks() * 512
        );
        assert_eq!(result.total_files, 1);
        assert_eq!(result.total_exclusive_bytes, 0);
    }
    #[test]
    fn nested_sensitive_paths_and_custom_blocks() {
        let d = tempdir().unwrap();
        let p = d.path().canonicalize().unwrap();
        let folder = p.join("mixed");
        fs::create_dir(&folder).unwrap();
        fs::write(folder.join("db.sqlite"), [7; 8192]).unwrap();
        let safe = p.join("safe");
        fs::create_dir(&safe).unwrap();
        let child = safe.join("child");
        fs::write(&child, [5; 8192]).unwrap();
        let custom = vec![child.to_str().unwrap().into()];
        let scan = scan_directory_with_protected(p.to_str().unwrap(), &custom, &flag()).unwrap();
        assert!(scan.entries.iter().all(|x| x.protected));
        let plan = build_disk_trash_items_with_protected(
            p.to_str().unwrap(),
            &[custom[0].clone(), safe.to_string_lossy().into_owned()],
            &custom,
        )
        .unwrap();
        assert_eq!(plan.len(), 1);
        assert!(plan[0].protected && !plan[0].selected_by_default && plan[0].bytes == 0);
    }
}
