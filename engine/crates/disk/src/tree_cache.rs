use crate::{DiskEntry, DiskScanResult, Ledger, Partial, trash_protection, user_home};
use jwalk::WalkDir;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use talos_protocol::now_iso8601;
use talos_security::fs_guard::canonical_no_symlink;
use talos_security::{SecurityError, protection};

const ACCOUNTING_NOTE: &str = "硬链接跨目录计一次。APFS 同族共享块按最大共享量估算并归入首个路径；部分共享时存在误差。独占量不等于清理承诺，未知卷按分配量估算。";
const MAX_CACHED_FILES_PER_DIR: usize = 200;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DiskCache {
    pub version: u32,
    pub nodes: HashMap<String, DiskScanResult>,
}

impl DiskCache {
    pub fn cache_path(home: &Path) -> PathBuf {
        if let Some(p) = std::env::var_os("TALOS_ORBIT_DISK_CACHE") {
            return PathBuf::from(p);
        }
        home.join("Library/Caches/local.talos.orbit/disk-cache.json")
    }

    pub fn load(home: &Path) -> Self {
        let path = Self::cache_path(home);
        let Ok(bytes) = fs::read(&path) else {
            return Self {
                version: 1,
                nodes: HashMap::new(),
            };
        };
        serde_json::from_slice(&bytes).unwrap_or(Self {
            version: 1,
            nodes: HashMap::new(),
        })
    }

    pub fn save(&self, home: &Path) {
        let path = Self::cache_path(home);
        let Some(parent) = path.parent() else {
            return;
        };
        if fs::create_dir_all(parent).is_err() {
            return;
        }
        let tmp = parent.join(format!(".disk-cache-{}.tmp", std::process::id()));
        if let Ok(bytes) = serde_json::to_vec(self)
            && fs::write(&tmp, bytes).is_ok()
        {
            let _ = fs::rename(&tmp, &path);
        } else {
            let _ = fs::remove_file(&tmp);
        }
    }

    pub fn lookup(&self, raw_path: &str) -> Option<DiskScanResult> {
        let key = canonical_no_symlink(raw_path)
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|_| raw_path.trim_end_matches('/').to_string());
        let key = if key.is_empty() { "/".to_string() } else { key };
        let mut res = self.nodes.get(&key)?.clone();
        res.from_cache = Some(true);
        res.cache_miss = None;
        if !Path::new(&res.root_path).exists() {
            res.missing_on_disk = Some(true);
        } else {
            res.missing_on_disk = None;
        }
        Some(res)
    }

    pub fn merge_scan(
        &mut self,
        root_key: &str,
        new_nodes: HashMap<String, DiskScanResult>,
        scanned_at: &str,
    ) {
        let prefix = if root_key == "/" {
            "/".to_string()
        } else {
            format!("{}/", root_key.trim_end_matches('/'))
        };
        self.nodes
            .retain(|k, _| k != root_key && !k.starts_with(&prefix));
        for (k, mut node) in new_nodes {
            node.scanned_at = Some(scanned_at.to_string());
            node.from_cache = Some(false);
            node.cache_miss = None;
            node.missing_on_disk = None;
            compact_node_files(&mut node);
            self.nodes.insert(k, node);
        }
        self.version = 1;
    }
}

fn compact_node_files(node: &mut DiskScanResult) {
    let mut dirs = Vec::new();
    let mut files = Vec::new();
    for entry in node.entries.drain(..) {
        if entry.is_dir {
            dirs.push(entry);
        } else {
            files.push(entry);
        }
    }
    if files.len() > MAX_CACHED_FILES_PER_DIR {
        let rest = files.split_off(MAX_CACHED_FILES_PER_DIR);
        let rest_count = rest.len();
        let mut summary = DiskEntry {
            id: format!("{}#__other_files__", node.root_path),
            name: format!("其余 {} 个文件", rest_count),
            path: node.root_path.clone(),
            is_dir: false,
            protected: true,
            protected_reason: Some("仅缓存前 200 个较大文件，点击「重新扫描」或到访达查看全部。".into()),
            ..Default::default()
        };
        for item in rest {
            summary.bytes += item.bytes;
            summary.file_count += item.file_count;
            summary.logical_bytes += item.logical_bytes;
            summary.allocated_bytes += item.allocated_bytes;
            summary.exclusive_bytes += item.exclusive_bytes;
            summary.shared_bytes += item.shared_bytes;
            summary.unknown_bytes += item.unknown_bytes;
            summary.permission_gaps += item.permission_gaps;
            summary.hard_link_duplicates += item.hard_link_duplicates;
        }
        if node.total_bytes > 0 {
            summary.percent_of_parent =
                (summary.bytes as f64 / node.total_bytes as f64 * 1000.).round() as f32 / 10.;
        }
        files.push(summary);
    }
    dirs.extend(files);
    dirs.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.name.cmp(&b.name)));
    node.entries = dirs;
}

#[derive(Default)]
struct RawDir {
    subdirs: Vec<PathBuf>,
    files: Vec<(PathBuf, fs::Metadata)>,
    gaps: u64,
    has_protected_child: bool,
    has_no_scan_child: bool,
}

pub fn scan_directory_tree_with_protected(
    raw_path: &str,
    custom: &[String],
    cancelled: &AtomicBool,
) -> Result<(DiskScanResult, HashMap<String, DiskScanResult>), SecurityError> {
    if protection::no_scan(Path::new(raw_path)) {
        return Err(SecurityError::PermissionViolation("私密目录不可扫描。".into()));
    }
    let root = canonical_no_symlink(raw_path)?;
    if protection::no_scan(&root) {
        return Err(SecurityError::PermissionViolation("私密目录不可扫描。".into()));
    }
    let root_meta = fs::symlink_metadata(&root)?;
    if !root_meta.is_dir() {
        return Err(SecurityError::InvalidPath("磁盘分析目标必须是目录。".into()));
    }
    let root_dev = root_meta.dev();
    let home = user_home();

    let mut raw_dirs: HashMap<PathBuf, RawDir> = HashMap::new();
    raw_dirs.insert(root.clone(), RawDir::default());

    let walker = WalkDir::new(&root)
        .skip_hidden(false)
        .follow_links(false)
        .parallelism(jwalk::Parallelism::RayonNewPool(0))
        .process_read_dir(move |_, _, _, children| {
            for entry in children.iter_mut().flatten() {
                if entry.file_type.is_dir()
                    && (protection::no_scan_name(&entry.file_name)
                        || entry.metadata().is_ok_and(|m| m.dev() != root_dev))
                {
                    entry.read_children_path = None;
                }
            }
        });

    for next in walker {
        if cancelled.load(Ordering::Relaxed) {
            let res = DiskScanResult {
                root_path: root.to_string_lossy().into_owned(),
                cancelled: true,
                ..Default::default()
            };
            return Ok((res, HashMap::new()));
        }
        let Ok(e) = next else {
            raw_dirs.entry(root.clone()).or_default().gaps += 1;
            continue;
        };
        let p = e.path();
        if p == root {
            continue;
        }
        let parent = p.parent().unwrap_or(&root).to_path_buf();
        if protection::no_scan_name(e.file_name()) {
            let rd = raw_dirs.entry(parent).or_default();
            rd.gaps += 1;
            rd.has_no_scan_child = true;
            continue;
        }
        match e.metadata() {
            Ok(m) if m.dev() == root_dev && m.is_dir() => {
                raw_dirs.entry(parent).or_default().subdirs.push(p.clone());
                raw_dirs.entry(p).or_default();
            }
            Ok(m) if m.dev() == root_dev && (m.is_file() || m.is_symlink()) => {
                let rd = raw_dirs.entry(parent).or_default();
                if protection::is_protected_entry(&p) {
                    rd.has_protected_child = true;
                }
                rd.files.push((p, m));
            }
            Ok(m) if m.dev() != root_dev => {}
            Err(_) => {
                raw_dirs.entry(parent).or_default().gaps += 1;
            }
            _ => {}
        }
    }

    if cancelled.load(Ordering::Relaxed) {
        let res = DiskScanResult {
            root_path: root.to_string_lossy().into_owned(),
            cancelled: true,
            ..Default::default()
        };
        return Ok((res, HashMap::new()));
    }

    let mut ledger = Ledger::default();
    let mut nodes: HashMap<String, DiskScanResult> = HashMap::new();
    let _root_summary = build_dir_node(
        &root,
        &raw_dirs,
        &home,
        custom,
        &mut ledger,
        &mut nodes,
    );

    let root_key = root.to_string_lossy().into_owned();
    let root_res = nodes.get(&root_key).cloned().unwrap_or_default();
    Ok((root_res, nodes))
}

fn build_dir_node(
    dir: &Path,
    raw_dirs: &HashMap<PathBuf, RawDir>,
    home: &Path,
    custom: &[String],
    ledger: &mut Ledger,
    nodes: &mut HashMap<String, DiskScanResult>,
) -> DiskEntry {
    let rd = raw_dirs.get(dir);
    let mut result = DiskScanResult {
        root_path: dir.to_string_lossy().into_owned(),
        accounting_note: ACCOUNTING_NOTE.into(),
        ..Default::default()
    };

    let mut subdirs = rd.map(|r| r.subdirs.clone()).unwrap_or_default();
    subdirs.sort();
    for sub in subdirs {
        let sub_entry = build_dir_node(&sub, raw_dirs, home, custom, ledger, nodes);
        accumulate_entry(&mut result, &sub_entry);
        result.entries.push(sub_entry);
    }

    let mut files = rd.map(|r| r.files.clone()).unwrap_or_default();
    files.sort_by(|a, b| a.0.cmp(&b.0));
    for (fpath, meta) in files {
        let mut p = Partial::default();
        let text = fpath.to_string_lossy().into_owned();
        p.entry.path = text.clone();
        p.entry.id = text;
        p.entry.name = fpath
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        p.entry.is_dir = false;
        let mut reason = trash_protection(&fpath, Path::new(""), Some(home))
            .1
            .or_else(|| protection::reason(&fpath, home, custom));
        if fpath.to_str().is_none() {
            reason = Some("路径编码无法安全识别。".into());
        }
        p.count(&fpath, &meta);
        p.entry.protected = reason.is_some();
        p.entry.protected_reason = reason;
        let f_entry = p.finish(ledger);
        accumulate_entry(&mut result, &f_entry);
        result.entries.push(f_entry);
    }

    if let Some(r) = rd {
        result.permission_gaps += r.gaps;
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

    let dir_str = result.root_path.clone();
    let mut dir_reason = trash_protection(dir, Path::new(""), Some(home))
        .1
        .or_else(|| protection::reason(dir, home, custom));
    if dir.to_str().is_none() {
        dir_reason = Some("路径编码无法安全识别。".into());
    }
    if dir_reason.is_none() && rd.is_some_and(|r| r.has_protected_child) {
        dir_reason = Some("目录内含受保护文件，请进入下一级查看。".into());
    }
    if rd.is_some_and(|r| r.has_no_scan_child) {
        dir_reason = Some("含未扫描的私密项目，已阻止移除。".into());
    }
    if result.permission_gaps > 0 {
        dir_reason = Some("扫描不完整，已禁止移除。".into());
    }

    let summary = DiskEntry {
        id: dir_str.clone(),
        name: dir
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "/".into()),
        path: dir_str.clone(),
        is_dir: true,
        bytes: result.total_bytes,
        file_count: result.total_files,
        percent_of_parent: 0.0,
        protected: dir_reason.is_some(),
        protected_reason: dir_reason,
        permission_gaps: result.permission_gaps,
        logical_bytes: result.total_logical_bytes,
        allocated_bytes: result.total_allocated_bytes,
        exclusive_bytes: result.total_exclusive_bytes,
        shared_bytes: result.total_shared_bytes,
        unknown_bytes: result.total_unknown_bytes,
        hard_link_duplicates: result.hard_link_duplicates,
    };

    nodes.insert(dir_str, result);
    summary
}

fn accumulate_entry(result: &mut DiskScanResult, e: &DiskEntry) {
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
}

pub fn handle_disk_scan_cached(
    raw_path: &str,
    custom: &[String],
    home: &Path,
    force_refresh: bool,
    cache_only: bool,
    cache: &mut DiskCache,
    cancelled: &AtomicBool,
) -> Result<DiskScanResult, SecurityError> {
    if !force_refresh {
        if let Some(hit) = cache.lookup(raw_path) {
            return Ok(hit);
        }
        if cache_only {
            return Ok(DiskScanResult {
                root_path: raw_path.to_string(),
                cache_miss: Some(true),
                ..Default::default()
            });
        }
    }

    let (mut root_res, nodes) = scan_directory_tree_with_protected(raw_path, custom, cancelled)?;
    if root_res.cancelled {
        return Ok(root_res);
    }
    let ts = now_iso8601();
    let root_key = root_res.root_path.clone();
    cache.merge_scan(&root_key, nodes, &ts);
    cache.save(home);
    root_res.scanned_at = Some(ts);
    root_res.from_cache = Some(false);
    Ok(root_res)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use tempfile::tempdir;

    #[test]
    fn tree_cache_serves_subdirectories_without_rescan() {
        let dir = tempdir().unwrap();
        let sub = dir.path().join("alpha");
        let nested = sub.join("beta");
        fs::create_dir_all(&nested).unwrap();
        fs::write(nested.join("big.bin"), vec![1u8; 4096]).unwrap();
        fs::write(sub.join("one.txt"), vec![2u8; 2048]).unwrap();

        let cache_dir = tempdir().unwrap();
        let cancel = Arc::new(AtomicBool::new(false));
        let mut cache = DiskCache::default();

        let root_res = handle_disk_scan_cached(
            dir.path().to_str().unwrap(),
            &[],
            cache_dir.path(),
            false,
            false,
            &mut cache,
            &cancel,
        )
        .unwrap();
        assert_eq!(root_res.total_files, 2);
        assert_eq!(root_res.from_cache, Some(false));
        assert!(root_res.scanned_at.is_some());

        // Subdirectory lookup hits cache immediately without rescanning
        let sub_res = handle_disk_scan_cached(
            sub.to_str().unwrap(),
            &[],
            cache_dir.path(),
            false,
            true,
            &mut cache,
            &cancel,
        )
        .unwrap();
        assert_eq!(sub_res.from_cache, Some(true));
        assert_eq!(sub_res.total_files, 2);
        assert_eq!(sub_res.entries.len(), 2);

        // Reload from disk persistence
        let loaded = DiskCache::load(cache_dir.path());
        let nested_res = loaded.lookup(nested.to_str().unwrap()).unwrap();
        assert_eq!(nested_res.total_files, 1);
        assert_eq!(nested_res.from_cache, Some(true));
    }
}
