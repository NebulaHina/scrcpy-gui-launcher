use eframe::egui::{self, Color32, Pos2, Rect, Stroke, Vec2};

/// 主題色票（依明／暗／自訂底色與是否有背景圖動態算出，對齊原版 Get-ThemeInfo）
#[derive(Debug, Clone, Copy)]
pub struct ThemePalette {
    pub is_dark: bool,
    pub has_image: bool,
    pub bg: Color32,
    pub fg: Color32,
    pub tip: Color32,
    pub card_fill: Color32,
    pub card_stroke: Color32,
    pub input_bg: Color32,
    pub btn_bg: Color32,
    pub btn_border: Color32,
    pub btn_hover: Color32,
    pub btn_down: Color32,
    pub primary_bg: Color32,
    pub primary_hover: Color32,
    pub primary_down: Color32,
    pub danger_bg: Color32,
    pub danger_border: Color32,
    pub green: Color32,
    pub amber: Color32,
    pub red: Color32,
    pub log_bg: Color32,
    pub log_border: Color32,
}

impl ThemePalette {
    pub fn from_config(color_hex: &str, has_image: bool) -> Self {
        let bg = parse_argb_hex(color_hex).unwrap_or(Color32::from_rgb(247, 250, 255));
        let luma = 0.299 * (bg.r() as f32) + 0.587 * (bg.g() as f32) + 0.114 * (bg.b() as f32);
        let is_dark = luma < 128.0;

        if is_dark {
            let card_fill = if has_image {
                Color32::from_rgba_unmultiplied(15, 20, 30, 178)
            } else {
                Color32::from_rgb(
                    bg.r().saturating_add(12),
                    bg.g().saturating_add(14),
                    bg.b().saturating_add(18),
                )
            };
            let btn_bg = if has_image {
                Color32::from_rgba_unmultiplied(36, 44, 60, 188)
            } else {
                Color32::from_rgb(46, 53, 68)
            };
            let btn_hover = if has_image {
                Color32::from_rgba_unmultiplied(54, 66, 88, 215)
            } else {
                Color32::from_rgb(62, 71, 90)
            };
            let btn_down = if has_image {
                Color32::from_rgba_unmultiplied(28, 34, 46, 225)
            } else {
                Color32::from_rgb(36, 42, 54)
            };
            let log_bg = if has_image {
                Color32::from_rgba_unmultiplied(12, 16, 24, 192)
            } else {
                Color32::from_rgb(22, 26, 36)
            };
            Self {
                is_dark: true,
                has_image,
                bg,
                fg: Color32::from_rgb(240, 244, 248),
                tip: Color32::from_rgb(184, 194, 210),
                card_fill,
                card_stroke: if has_image {
                    Color32::from_rgba_unmultiplied(255, 255, 255, 58)
                } else {
                    Color32::from_rgb(62, 72, 92)
                },
                input_bg: Color32::from_rgb(34, 40, 52),
                btn_bg,
                btn_border: if has_image {
                    Color32::from_rgba_unmultiplied(255, 255, 255, 68)
                } else {
                    Color32::from_rgb(88, 99, 122)
                },
                btn_hover,
                btn_down,
                primary_bg: Color32::from_rgb(59, 130, 246),
                primary_hover: Color32::from_rgb(96, 165, 250),
                primary_down: Color32::from_rgb(37, 99, 235),
                danger_bg: Color32::from_rgba_unmultiplied(220, 38, 38, 175),
                danger_border: Color32::from_rgb(248, 113, 113),
                green: Color32::from_rgb(74, 222, 128),
                amber: Color32::from_rgb(251, 191, 36),
                red: Color32::from_rgb(248, 113, 113),
                log_bg,
                log_border: Color32::from_rgba_unmultiplied(255, 255, 255, 65),
            }
        } else {
            let card_fill = if has_image {
                Color32::from_rgba_unmultiplied(255, 255, 255, 192)
            } else {
                Color32::from_rgb(255, 255, 255)
            };
            let btn_bg = if has_image {
                Color32::from_rgba_unmultiplied(255, 255, 255, 206)
            } else {
                Color32::from_rgb(255, 255, 255)
            };
            let btn_hover = Color32::from_rgb(235, 243, 255);
            let btn_down = Color32::from_rgb(214, 230, 254);
            let log_bg = if has_image {
                Color32::from_rgba_unmultiplied(248, 250, 253, 208)
            } else {
                Color32::from_rgb(248, 250, 252)
            };
            Self {
                is_dark: false,
                has_image,
                bg,
                fg: Color32::from_rgb(24, 28, 36),
                tip: Color32::from_rgb(86, 96, 112),
                card_fill,
                card_stroke: if has_image {
                    Color32::from_rgba_unmultiplied(150, 170, 200, 130)
                } else {
                    Color32::from_rgb(212, 220, 232)
                },
                input_bg: Color32::from_rgb(255, 255, 255),
                btn_bg,
                btn_border: Color32::from_rgb(194, 206, 222),
                btn_hover,
                btn_down,
                primary_bg: Color32::from_rgb(37, 99, 235),
                primary_hover: Color32::from_rgb(59, 130, 246),
                primary_down: Color32::from_rgb(29, 78, 216),
                danger_bg: Color32::from_rgba_unmultiplied(220, 38, 38, 205),
                danger_border: Color32::from_rgb(185, 28, 28),
                green: Color32::from_rgb(22, 140, 74),
                amber: Color32::from_rgb(180, 110, 10),
                red: Color32::from_rgb(200, 30, 30),
                log_bg,
                log_border: Color32::from_rgba_unmultiplied(120, 140, 170, 110),
            }
        }
    }
}

/// 解析 `#AARRGGBB` 或 `#RRGGBB` 色碼
pub fn parse_argb_hex(raw: &str) -> Option<Color32> {
    let hex = raw.trim().trim_start_matches('#');
    match hex.len() {
        8 => {
            let r = u8::from_str_radix(&hex[2..4], 16).ok()?;
            let g = u8::from_str_radix(&hex[4..6], 16).ok()?;
            let b = u8::from_str_radix(&hex[6..8], 16).ok()?;
            Some(Color32::from_rgb(r, g, b))
        }
        6 => {
            let r = u8::from_str_radix(&hex[0..2], 16).ok()?;
            let g = u8::from_str_radix(&hex[2..4], 16).ok()?;
            let b = u8::from_str_radix(&hex[4..6], 16).ok()?;
            Some(Color32::from_rgb(r, g, b))
        }
        _ => None,
    }
}

/// 輸出相容舊版 settings.json 的 `#FFRRGGBB` 字串
pub fn to_argb_hex(c: Color32) -> String {
    format!("#FF{:02X}{:02X}{:02X}", c.r(), c.g(), c.b())
}

/// 套用主題到 egui Context（支援明／暗／玻璃按鈕三態）
pub fn apply_theme(ctx: &egui::Context, p: &ThemePalette) {
    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = Vec2::new(7.0, 5.0);
    style.spacing.button_padding = Vec2::new(10.0, 5.0);

    let mut v = if p.is_dark {
        egui::Visuals::dark()
    } else {
        egui::Visuals::light()
    };
    v.window_fill = if p.has_image { p.card_fill } else { p.bg };
    v.panel_fill = Color32::TRANSPARENT;
    v.extreme_bg_color = p.input_bg;
    v.faint_bg_color = p.card_fill;
    v.selection.bg_fill = p.primary_bg;
    v.selection.stroke = Stroke::new(1.0_f32, p.primary_hover);

    v.widgets.noninteractive.bg_fill = p.card_fill;
    v.widgets.noninteractive.bg_stroke = Stroke::new(1.0_f32, p.card_stroke);
    v.widgets.noninteractive.fg_stroke = Stroke::new(1.0_f32, p.fg);
    v.widgets.noninteractive.rounding = egui::Rounding::same(7.0);

    v.widgets.inactive.bg_fill = p.btn_bg;
    v.widgets.inactive.weak_bg_fill = p.btn_bg;
    v.widgets.inactive.bg_stroke = Stroke::new(1.0_f32, p.btn_border);
    v.widgets.inactive.fg_stroke = Stroke::new(1.0_f32, p.fg);
    v.widgets.inactive.rounding = egui::Rounding::same(7.0);

    v.widgets.hovered.bg_fill = p.btn_hover;
    v.widgets.hovered.weak_bg_fill = p.btn_hover;
    v.widgets.hovered.bg_stroke = Stroke::new(1.0_f32, p.primary_bg);
    v.widgets.hovered.fg_stroke = Stroke::new(1.0_f32, p.fg);
    v.widgets.hovered.rounding = egui::Rounding::same(7.0);

    v.widgets.active.bg_fill = p.btn_down;
    v.widgets.active.weak_bg_fill = p.btn_down;
    v.widgets.active.bg_stroke = Stroke::new(1.0_f32, p.primary_down);
    v.widgets.active.fg_stroke = Stroke::new(1.0_f32, p.fg);
    v.widgets.active.rounding = egui::Rounding::same(7.0);

    style.visuals = v;
    ctx.set_style(style);
}

/// 繪製底色與自訂背景圖（等比例縮放、水平置中、垂直貼齊視窗底部，對齊原版 New-BgImage）
pub fn paint_window_background(
    ctx: &egui::Context,
    palette: &ThemePalette,
    bg_tex: Option<&egui::TextureHandle>,
) {
    let screen = ctx.screen_rect();
    let painter = ctx.layer_painter(egui::LayerId::background());
    painter.rect_filled(screen, 0.0, palette.bg);

    if let Some(tex) = bg_tex {
        let sz = tex.size_vec2();
        if sz.x > 0.0 && sz.y > 0.0 {
            let scale = (screen.width() / sz.x).min(screen.height() / sz.y);
            let dw = sz.x * scale;
            let dh = sz.y * scale;
            let x = screen.left() + (screen.width() - dw) * 0.5;
            let y = screen.bottom() - dh;
            let dst = Rect::from_min_size(Pos2::new(x, y), Vec2::new(dw, dh));
            painter.image(
                tex.id(),
                dst,
                Rect::from_min_max(Pos2::ZERO, Pos2::new(1.0, 1.0)),
                Color32::WHITE,
            );
        }
    }
}

/// 同步 Windows 11 標題列深淺色（DwmSetWindowAttribute）
#[cfg(windows)]
pub fn sync_native_titlebar_dark(window_title: &str, dark: bool) {
    use windows::core::PCWSTR;
    use windows::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWINDOWATTRIBUTE};
    use windows::Win32::UI::WindowsAndMessaging::FindWindowW;

    let wide: Vec<u16> = window_title
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();
    let val: i32 = if dark { 1 } else { 0 };
    unsafe {
        if let Ok(hwnd) = FindWindowW(PCWSTR::null(), PCWSTR(wide.as_ptr())) {
            if !hwnd.0.is_null() {
                let ptr = &val as *const i32 as *const core::ffi::c_void;
                let _ = DwmSetWindowAttribute(hwnd, DWMWINDOWATTRIBUTE(20), ptr, 4);
                let _ = DwmSetWindowAttribute(hwnd, DWMWINDOWATTRIBUTE(19), ptr, 4);
            }
        }
    }
}

#[cfg(not(windows))]
pub fn sync_native_titlebar_dark(_window_title: &str, _dark: bool) {}
