use crate::paths::AppPaths;
use anyhow::{Context, Result};
use chrono::Local;
use std::path::{Path, PathBuf};
use std::process::Command;

/// 取得實際錄影資料夾（設定為空時退回 `%USERPROFILE%\Videos\scrcpy`）
pub fn resolve_record_dir(configured: &str) -> PathBuf {
    let trimmed = configured.trim();
    if trimmed.is_empty() {
        return AppPaths::default_record_dir();
    }
    let p = PathBuf::from(trimmed);
    let is_video_file = p
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| matches!(e.to_ascii_lowercase().as_str(), "mp4" | "mkv" | "webm"))
        .unwrap_or(false);
    if is_video_file {
        p.parent()
            .filter(|par| !par.as_os_str().is_empty())
            .map(Path::to_path_buf)
            .unwrap_or_else(AppPaths::default_record_dir)
    } else {
        p
    }
}

/// 取得實際截圖資料夾（設定為空時退回 `%USERPROFILE%\Pictures\scrcpy`）
pub fn resolve_shot_dir(configured: &str) -> PathBuf {
    let trimmed = configured.trim();
    if trimmed.is_empty() {
        AppPaths::default_shot_dir()
    } else {
        PathBuf::from(trimmed)
    }
}

/// 依規則產生錄影輸出路徑：
/// - `RecStamp` 開啟：`<model>_<yyyyMMdd_HHmmss>[_<n>].mp4`
/// - `RecStamp` 關閉：`<model>_<序號>[_<n>].mp4`（自動找下一個不衝突序號）
pub fn build_record_path(
    configured_record_path: &str,
    model: &str,
    rec_stamp: bool,
    multi_index: Option<usize>,
) -> Result<PathBuf> {
    let dir = resolve_record_dir(configured_record_path);
    std::fs::create_dir_all(&dir)
        .with_context(|| format!("建立錄影目錄失敗：{}", dir.display()))?;

    let safe_model = sanitize_filename(model);
    let multi_suffix = multi_index.map(|n| format!("_{n}")).unwrap_or_default();

    if rec_stamp {
        let ts = Local::now().format("%Y%m%d_%H%M%S").to_string();
        let base = format!("{safe_model}_{ts}{multi_suffix}");
        let mut cand = dir.join(format!("{base}.mp4"));
        let mut idx = 1u32;
        while cand.exists() {
            cand = dir.join(format!("{base}_{idx}.mp4"));
            idx += 1;
        }
        Ok(cand)
    } else {
        let mut seq = 1u32;
        loop {
            let cand = dir.join(format!("{safe_model}_{seq:03}{multi_suffix}.mp4"));
            if !cand.exists() {
                return Ok(cand);
            }
            seq += 1;
        }
    }
}

/// 產生截圖路徑：`<model>_<yyyyMMdd_HHmmss>.png`（檔名衝突加 `_1`、`_2`…）
pub fn build_screenshot_path(configured_shot_dir: &str, model: &str) -> Result<PathBuf> {
    let dir = resolve_shot_dir(configured_shot_dir);
    std::fs::create_dir_all(&dir)
        .with_context(|| format!("建立截圖目錄失敗：{}", dir.display()))?;

    let safe_model = sanitize_filename(model);
    let ts = Local::now().format("%Y%m%d_%H%M%S").to_string();
    let base = format!("{safe_model}_{ts}");
    let mut cand = dir.join(format!("{base}.png"));
    let mut idx = 1u32;
    while cand.exists() {
        cand = dir.join(format!("{base}_{idx}.png"));
        idx += 1;
    }
    Ok(cand)
}

/// 用 Windows Explorer 開啟資料夾或反白選取檔案
pub fn open_in_explorer(path: &Path, select_file: bool) -> Result<()> {
    if !select_file {
        std::fs::create_dir_all(path)
            .with_context(|| format!("建立目錄失敗：{}", path.display()))?;
    }
    let mut cmd = Command::new("explorer.exe");
    if select_file && path.is_file() {
        cmd.arg(format!("/select,{}", path.display()));
    } else if path.is_file() {
        if let Some(parent) = path.parent() {
            cmd.arg(parent);
        } else {
            cmd.arg(path);
        }
    } else {
        cmd.arg(path);
    }
    cmd.spawn().context("啟動 explorer.exe 失敗")?;
    Ok(())
}

fn sanitize_filename(raw: &str) -> String {
    let s: String = raw
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    if s.is_empty() {
        "scrcpy".to_string()
    } else {
        s
    }
}
