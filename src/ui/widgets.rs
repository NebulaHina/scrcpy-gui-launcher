use crate::ui::theme::ThemePalette;
use eframe::egui::{self, Color32, Response, Sense, Stroke, Ui, Vec2};

/// 半透明純色卡片＋1px 描邊（egui 無原生 backdrop blur，依 SPEC 採純色半透明玻璃質感）
pub fn glass_card(p: &ThemePalette) -> egui::Frame {
    egui::Frame::none()
        .fill(p.card_fill)
        .rounding(10.0)
        .stroke(Stroke::new(1.0_f32, p.card_stroke))
        .inner_margin(egui::Margin::symmetric(12.0, 9.0))
}

/// 卡片區段標題
pub fn section_title(ui: &mut Ui, title: &str, p: &ThemePalette) {
    ui.label(
        egui::RichText::new(title)
            .size(12.5)
            .strong()
            .color(p.tip),
    );
    ui.add_space(4.0);
}

/// 玻璃風格次要按鈕（半透明底色＋1px 描邊＋hover/down 三態）
pub fn glass_button(ui: &mut Ui, text: &str, p: &ThemePalette, min_size: Vec2) -> Response {
    let (rect, resp) = ui.allocate_exact_size(
        Vec2::new(min_size.x.max(10.0), min_size.y.max(26.0)),
        Sense::click(),
    );
    let fill = if resp.is_pointer_button_down_on() {
        p.btn_down
    } else if resp.hovered() {
        p.btn_hover
    } else {
        p.btn_bg
    };
    let border = if resp.hovered() {
        p.primary_bg
    } else {
        p.btn_border
    };
    let painter = ui.painter();
    painter.rect(rect, 7.0, fill, Stroke::new(1.0_f32, border));
    painter.text(
        rect.center(),
        egui::Align2::CENTER_CENTER,
        text,
        egui::FontId::proportional(12.5),
        p.fg,
    );
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

/// 自適應寬度的玻璃按鈕
pub fn glass_button_auto(ui: &mut Ui, text: &str, p: &ThemePalette, height: f32) -> Response {
    let galley = ui.painter().layout_no_wrap(
        text.to_string(),
        egui::FontId::proportional(12.5),
        p.fg,
    );
    let w = (galley.size().x + 20.0).max(56.0);
    glass_button(ui, text, p, Vec2::new(w, height))
}

/// 主要強調動作按鈕（例如「▶ 啟動鏡像」；三態 hover/down）
pub fn primary_button(ui: &mut Ui, text: &str, p: &ThemePalette, min_size: Vec2) -> Response {
    let (rect, resp) = ui.allocate_exact_size(min_size, Sense::click());
    let fill = if resp.is_pointer_button_down_on() {
        p.primary_down
    } else if resp.hovered() {
        p.primary_hover
    } else {
        p.primary_bg
    };
    let painter = ui.painter();
    painter.rect(rect, 8.0, fill, Stroke::new(1.0_f32, p.primary_hover));
    painter.text(
        rect.center(),
        egui::Align2::CENTER_CENTER,
        text,
        egui::FontId::proportional(13.5),
        Color32::WHITE,
    );
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

/// 停止／危險操作按鈕（例如「■ 停止」；三態 hover/down）
pub fn danger_button(ui: &mut Ui, text: &str, p: &ThemePalette, min_size: Vec2) -> Response {
    let (rect, resp) = ui.allocate_exact_size(min_size, Sense::click());
    let fill = if resp.is_pointer_button_down_on() {
        Color32::from_rgb(153, 27, 27)
    } else if resp.hovered() {
        Color32::from_rgb(220, 38, 38)
    } else {
        p.danger_bg
    };
    let painter = ui.painter();
    painter.rect(rect, 8.0, fill, Stroke::new(1.0_f32, p.danger_border));
    painter.text(
        rect.center(),
        egui::Align2::CENTER_CENTER,
        text,
        egui::FontId::proportional(13.0),
        Color32::WHITE,
    );
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

/// 單選膠囊鈕（解析度／幀率／碼率）
pub fn radio_chip(ui: &mut Ui, selected: bool, label: &str, p: &ThemePalette) -> Response {
    let (rect, resp) = ui.allocate_exact_size(Vec2::new(66.0, 26.0), Sense::click());
    let fill = if selected {
        p.primary_bg
    } else if resp.hovered() {
        p.btn_hover
    } else {
        p.btn_bg
    };
    let border = if selected {
        p.primary_hover
    } else {
        p.btn_border
    };
    let txt_col = if selected { Color32::WHITE } else { p.fg };
    ui.painter()
        .rect(rect, 6.0, fill, Stroke::new(1.0_f32, border));
    ui.painter().text(
        rect.center(),
        egui::Align2::CENTER_CENTER,
        label,
        egui::FontId::proportional(12.0),
        txt_col,
    );
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

/// 可自由打字的下拉選單（左側輸入框 ＋ 右側「▾」展開固定清單）
pub fn editable_dropdown(
    ui: &mut Ui,
    id_salt: &str,
    value: &mut String,
    hint: &str,
    options: &[String],
    total_width: f32,
    p: &ThemePalette,
) -> bool {
    let mut changed = false;
    let popup_id = ui.make_persistent_id(id_salt);
    let input_w = (total_width - 28.0).max(80.0);

    let row_resp = ui.horizontal(|ui| {
        ui.spacing_mut().item_spacing.x = 2.0;
        let edit_resp = ui.add(
            egui::TextEdit::singleline(value)
                .hint_text(hint)
                .desired_width(input_w),
        );
        if edit_resp.changed() {
            changed = true;
        }
        let btn_resp = glass_button(ui, "▾", p, Vec2::new(24.0, 24.0));
        if btn_resp.clicked() {
            ui.memory_mut(|m| m.toggle_popup(popup_id));
        }
        edit_resp.union(btn_resp)
    });

    egui::popup_below_widget(
        ui,
        popup_id,
        &row_resp.inner,
        egui::PopupCloseBehavior::CloseOnClick,
        |ui| {
            ui.set_min_width(total_width.max(180.0));
            egui::ScrollArea::vertical()
                .max_height(240.0)
                .show(ui, |ui| {
                    if options.is_empty() {
                        ui.label(egui::RichText::new("（無清單項目，可直接輸入）").color(p.tip));
                    } else {
                        for item in options {
                            let is_sel = value == item;
                            if ui.selectable_label(is_sel, item).clicked() {
                                *value = item.clone();
                                changed = true;
                            }
                        }
                    }
                });
        },
    );

    changed
}
