/// 五個模式下拉清單（對齊 SPEC.md 第 11 節）
pub const MODE_NAMES: &[&str] = &[
    "自訂",
    "看劇（虛擬螢幕）",
    "玩遊戲",
    "錄影（純錄影）",
    "虛擬攝影機（手機鏡頭）",
];

pub const MODE_CUSTOM: usize = 0;
pub const MODE_DRAMA: usize = 1;
pub const MODE_GAME: usize = 2;
pub const MODE_RECORD: usize = 3;
pub const MODE_CAMERA: usize = 4;

/// 模式套用所需的視訊／選項狀態視圖
#[derive(Debug, Clone)]
pub struct ModeFields {
    pub mode_index: usize,
    pub size: String,
    pub fps: String,
    pub bitrate: String,
    pub new_display: bool,
    pub new_display_size_text: String,
    pub stay_awake: bool,
    pub always_on_top: bool,
    pub turn_screen_off: bool,
    pub audio_index: usize,
    pub no_control: bool,
    pub no_window: bool,
    pub borderless: bool,
    pub record: bool,
}

/// 依 SPEC.md 第 11 節套用預設值，並回傳一行模式摘要
pub fn apply_mode(mode_index: usize, f: &mut ModeFields) -> Option<String> {
    f.mode_index = mode_index.min(MODE_CAMERA);
    match f.mode_index {
        MODE_DRAMA => {
            f.new_display = true;
            f.new_display_size_text = "2560x1440（16:9）".to_string();
            f.size = "原始".to_string();
            f.fps = "60".to_string();
            f.bitrate = "8M".to_string();
            f.stay_awake = true;
            f.always_on_top = true;
            f.turn_screen_off = false;
            f.audio_index = 1;
            f.no_control = false;
            f.no_window = false;
            f.borderless = true;
            f.record = false;
        }
        MODE_GAME => {
            f.new_display = false;
            f.size = "原始".to_string();
            f.fps = "120".to_string();
            f.bitrate = "16M".to_string();
            f.stay_awake = true;
            f.always_on_top = false;
            f.turn_screen_off = true;
            f.audio_index = 1;
            f.no_control = false;
            f.no_window = false;
            f.borderless = false;
            f.record = false;
        }
        MODE_RECORD => {
            f.new_display = false;
            f.size = "1080".to_string();
            f.fps = "60".to_string();
            f.bitrate = "8M".to_string();
            f.stay_awake = true;
            f.always_on_top = false;
            f.turn_screen_off = true;
            f.audio_index = 0;
            f.no_control = false;
            f.no_window = true;
            f.borderless = false;
            f.record = true;
        }
        MODE_CAMERA => {
            f.new_display = false;
            f.size = "原始".to_string();
            f.fps = "30".to_string();
            f.bitrate = "8M".to_string();
            f.stay_awake = true;
            f.always_on_top = true;
            f.turn_screen_off = false;
            f.audio_index = 0;
            f.no_control = true;
            f.no_window = false;
            f.borderless = true;
            f.record = false;
        }
        _ => return None,
    }
    Some(format_mode_summary(f))
}

/// 產生日誌用的一行摘要：`模式：<name>（<來源>、<fps>、<碼率>、<視窗>、<音訊>）`
pub fn format_mode_summary(f: &ModeFields) -> String {
    let name = MODE_NAMES.get(f.mode_index).copied().unwrap_or("自訂");
    let src = if f.mode_index == MODE_CAMERA {
        "鏡頭".to_string()
    } else if f.new_display {
        format!("虛擬螢幕 {}", f.new_display_size_text)
    } else {
        "手機原畫面".to_string()
    };
    let fps = if f.fps == "不限" {
        "不限幀率".to_string()
    } else {
        format!("{}fps", f.fps)
    };
    let win = if f.no_window {
        "不開視窗（純錄影）"
    } else if f.always_on_top {
        "視窗置頂"
    } else {
        "一般視窗"
    };
    let aud = match f.audio_index {
        0 => "音訊關閉",
        1 => "音訊電腦出聲",
        2 => "音訊兩邊出聲",
        3 => "音訊麥克風",
        _ => "音訊電腦出聲",
    };
    format!("模式：{name}（{src}、{fps}、{}、{win}、{aud}）", f.bitrate)
}
