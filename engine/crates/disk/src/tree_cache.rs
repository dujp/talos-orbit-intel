use crate::{DiskEntry, DiskScanResult, scan_directory_with_protected};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use talos_protocol::now_iso8601;
use talos_security::SecurityError;
use talos_security::fs_guard::canonical_no_symlink;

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
                version: 2,
                nodes: HashMap::new(),
            };
        };
        let parsed: Self = serde_json::from_slice(&bytes).unwrap_or_default();
        if parsed.version != 2 {
            return Self {
                version: 2,
                nodes: HashMap::new(),
            };
        }
        parsed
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

    fn normalize_key(raw_path: &str) -> String {
        if let Ok(p) = canonical_no_symlink(raw_path) {
            return p.to_string_lossy().into_owned();
        }
        let path = Path::new(raw_path);
        if let (Some(parent), Some(name)) = (path.parent(), path.file_name())
            && let Some(parent_str) = parent.to_str()
            && let Ok(canon_parent) = canonical_no_symlink(parent_str)
        {
            return canon_parent.join(name).to_string_lossy().into_owned();
        }
        let key = raw_path.trim_end_matches('/').to_string();
        if key.is_empty() { "/".to_string() } else { key }
    }

    pub fn lookup(&self, raw_path: &str) -> Option<DiskScanResult> {
        let key = Self::normalize_key(raw_path);
        let mut res = self.nodes.get(&key)?.clone();
        if res.accounting_note.is_empty() {
            res.accounting_note = ACCOUNTING_NOTE.into();
        }
        res.from_cache = Some(true);
        res.cache_miss = None;
        res.missing_on_disk = if Path::new(&res.root_path).exists() {
            None
        } else {
            Some(true)
        };
        Some(res)
    }

    pub fn evict_missing(&mut self, raw_path: &str) -> bool {
        let key = Self::normalize_key(raw_path);
        let prefix = if key == "/" {
            "/".to_string()
        } else {
            format!("{}/", key.trim_end_matches('/'))
        };
        let before = self.nodes.len();
        self.nodes.retain(|k, _| k != &key && !k.starts_with(&prefix));
        self.nodes.len() != before
    }

    pub fn put_node(&mut self, mut node: DiskScanResult, scanned_at: &str) {
        let key = node.root_path.clone();
        node.scanned_at = Some(scanned_at.to_string());
        node.from_cache = Some(false);
        node.cache_miss = None;
        node.missing_on_disk = None;
        node.accounting_note = String::new();
        compact_node_files(&mut node);
        self.version = 2;
        self.nodes.insert(key, node);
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

pub fn handle_disk_scan_cached(
    raw_path: &str,
    custom: &[String],
    home: &Path,
    force_refresh: bool,
    cache_only: bool,
    cache: &mut DiskCache,
    cancelled: &Arc<AtomicBool>,
) -> Result<DiskScanResult, SecurityError> {
    if !force_refresh {
        if let Some(hit) = cache.lookup(raw_path) {
            if hit.missing_on_disk == Some(true) {
                if cache.evict_missing(raw_path) {
                    cache.save(home);
                }
                return Ok(hit);
            }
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

    let mut res = scan_directory_with_protected(raw_path, custom, cancelled)?;
    if res.cancelled {
        return Ok(res);
    }
    let ts = now_iso8601();
    cache.put_node(res.clone(), &ts);
    cache.save(home);
    res.scanned_at = Some(ts);
    res.from_cache = Some(false);
    Ok(res)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use tempfile::tempdir;

    #[test]
    fn lazy_cache_stores_each_visited_directory_and_evicts_deleted() {
        let dir = tempdir().unwrap();
        let sub = dir.path().join("alpha");
        let nested = sub.join("beta");
        fs::create_dir_all(&nested).unwrap();
        fs::write(nested.join("big.bin"), vec![1u8; 4096]).unwrap();
        fs::write(sub.join("one.txt"), vec![2u8; 2048]).unwrap();

        let cache_dir = tempdir().unwrap();
        let cancel = Arc::new(AtomicBool::new(false));
        let mut cache = DiskCache::default();

        // 1. Scan root: only root is cached, not nested yet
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
        assert!(cache.lookup(sub.to_str().unwrap()).is_none());

        // 2. Click into `sub`: scans `sub` and caches it
        let sub_res = handle_disk_scan_cached(
            sub.to_str().unwrap(),
            &[],
            cache_dir.path(),
            false,
            false,
            &mut cache,
            &cancel,
        )
        .unwrap();
        assert_eq!(sub_res.from_cache, Some(false));
        assert_eq!(sub_res.entries.len(), 2);

        // 3. Re-visiting `sub` (even after reload from disk) hits cache in O(1)
        let mut loaded = DiskCache::load(cache_dir.path());
        let sub_cached = handle_disk_scan_cached(
            sub.to_str().unwrap(),
            &[],
            cache_dir.path(),
            false,
            true,
            &mut loaded,
            &cancel,
        )
        .unwrap();
        assert_eq!(sub_cached.from_cache, Some(true));
        assert_eq!(sub_cached.total_files, 2);

        // 4. Delete `sub` on disk, then visit: detects missing and evicts from cache
        fs::remove_dir_all(&sub).unwrap();
        let gone = handle_disk_scan_cached(
            sub.to_str().unwrap(),
            &[],
            cache_dir.path(),
            false,
            false,
            &mut loaded,
            &cancel,
        )
        .unwrap();
        assert_eq!(gone.missing_on_disk, Some(true));
        assert!(DiskCache::load(cache_dir.path()).lookup(sub.to_str().unwrap()).is_none());
    }
}
