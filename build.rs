use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=assets/bigfish.ico");
    println!("cargo:rerun-if-changed=assets/app.rc");
    println!("cargo:rerun-if-changed=assets/app.manifest");
    println!("cargo:rerun-if-changed=assets/icon_64.rgba");
    println!("cargo:rerun-if-changed=assets/app-labels.json");

    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }

    let manifest_dir = match env::var("CARGO_MANIFEST_DIR") {
        Ok(v) => PathBuf::from(v),
        Err(_) => return,
    };
    let out_dir = match env::var("OUT_DIR") {
        Ok(v) => PathBuf::from(v),
        Err(_) => return,
    };

    // 1. 以 Windows SDK rc.exe 編譯 bigfish.ico 資源並連結到 exe
    let rc_file = manifest_dir.join("assets").join("app.rc");
    let ico_file = manifest_dir.join("assets").join("bigfish.ico");
    if rc_file.is_file() && ico_file.is_file() {
        let res_file = out_dir.join("app.res");
        if let Some(rc_exe) = find_rc_exe() {
            let status = Command::new(&rc_exe)
                .args([
                    "/nologo",
                    "/fo",
                    &res_file.to_string_lossy(),
                    &rc_file.to_string_lossy(),
                ])
                .status();

            match status {
                Ok(st) if st.success() && res_file.is_file() => {
                    println!("cargo:rustc-link-arg-bins={}", res_file.display());
                }
                Ok(st) => {
                    println!("cargo:warning=rc.exe 結束碼 {st}，略過內嵌 PE 圖示");
                }
                Err(e) => {
                    println!("cargo:warning=呼叫 rc.exe 失敗 ({e})，略過內嵌 PE 圖示");
                }
            }
        } else {
            println!("cargo:warning=找不到 Windows SDK rc.exe，略過內嵌 PE 圖示");
        }
    }

    // 2. 內嵌 PerMonitorV2 DPI awareness Manifest（僅限執行檔，避免干擾單元測試二進位）
    let manifest_file = manifest_dir.join("assets").join("app.manifest");
    if manifest_file.is_file() {
        println!("cargo:rustc-link-arg-bins=/MANIFEST:EMBED");
        println!(
            "cargo:rustc-link-arg-bins=/MANIFESTINPUT:{}",
            manifest_file.display()
        );
    }
}

fn find_rc_exe() -> Option<PathBuf> {
    if let Ok(path_var) = env::var("PATH") {
        for dir in env::split_paths(&path_var) {
            let cand = dir.join("rc.exe");
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    let kits = Path::new(r"C:\Program Files (x86)\Windows Kits\10\bin");
    if let Ok(rd) = std::fs::read_dir(kits) {
        let mut vers: Vec<PathBuf> = rd
            .flatten()
            .map(|e| e.path().join("x64").join("rc.exe"))
            .filter(|p| p.is_file())
            .collect();
        vers.sort();
        if let Some(latest) = vers.pop() {
            return Some(latest);
        }
    }
    None
}
