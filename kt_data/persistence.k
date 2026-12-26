// KTrade Core — Atomic Local Workspace Persistence (`~/.config/ktrade/workspace.json`)
// Persists theme, locale, layout, active symbol/timeframe/style, visual toggles,
// favorite drawing stars, price alerts, and all serialized drawings via atomic rename.

namespace kt_store;

import std;
import json;
import os;
import math;
import ktrade_core;

struct PersistedState {
    schema_version:   i32 = 1,
    dark_theme:       bool = true,
    locale_code:      u8[..16] = "en",
    grid_rows:        i32 = 1,
    grid_cols:        i32 = 1,
    active_symbol:    u8[..32] = "BTCUSDT",
    active_timeframe: u8[..16] = "1D",
    price_style_ord:  i32 = 0,
    tz_idx:           i32 = 0,
    session_ord:      i32 = 2,
    show_volume:      bool = true,
    show_vpvr:        bool = false,
    show_grid_v:      bool = true,
    show_grid_h:      bool = true,
    show_watermark:   bool = true,
    fav_drawings:     bool[96] = [false; 96],
    alerts:           kt_model::PriceAlert[16] = [kt_model::PriceAlert { .. }; 16],
    alert_count:      i32 = 0,
}

fn default_config_path(out: u8[>..]&) -> bool {
    out.clear();
    var home: u8[>..] = [];
    if !env("HOME", home) || home.len == 0 { return false; }
    out.append(home[..]);
    out.append("/.config/ktrade/workspace.json");
    true
}

fn parent_dir_of(path: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var last_slash: i64 = -1;
    for i in 0..path.len {
        if path[i] == '/' { last_slash = i; }
    }
    if last_slash <= 0 { return false; }
    out.append(path[0..last_slash]);
    true
}

fn append_bool(out: u8[>..]&, v: bool) {
    if v { out.append("true"); } else { out.append("false"); }
}

fn serialize_workspace_json(st: const PersistedState&, drawings: const kt_draw::DrawingStore&, out: u8[>..]&) {
    out.clear();
    out.append("{\"version\":1,\"dark\":");
    append_bool(out, st.dark_theme);
    out.append(",\"locale\":");
    json::format_string(out, st.locale_code[..]);
    out.append(",\"rows\":");
    format(out, clamp(st.grid_rows, 1, 4));
    out.append(",\"cols\":");
    format(out, clamp(st.grid_cols, 1, 4));
    out.append(",\"symbol\":");
    json::format_string(out, st.active_symbol[..]);
    out.append(",\"tf\":");
    json::format_string(out, st.active_timeframe[..]);
    out.append(",\"style\":");
    format(out, clamp(st.price_style_ord, 0, 12));
    out.append(",\"tz\":");
    format(out, clamp(st.tz_idx, 0, 5));
    out.append(",\"session\":");
    format(out, clamp(st.session_ord, 0, 2));
    out.append(",\"vol\":");
    append_bool(out, st.show_volume);
    out.append(",\"vpvr\":");
    append_bool(out, st.show_vpvr);
    out.append(",\"gv\":");
    append_bool(out, st.show_grid_v);
    out.append(",\"gh\":");
    append_bool(out, st.show_grid_h);
    out.append(",\"wm\":");
    append_bool(out, st.show_watermark);

    // Favorite drawing indices
    out.append(",\"favs\":[");
    var first_f = true;
    for i in 0..96 {
        if st.fav_drawings[i] {
            if !first_f { out.push(','); }
            first_f = false;
            format(out, i);
        }
    }

    // Price alerts
    out.append("],\"alerts\":[");
    let ac = clamp(st.alert_count, 0, 16);
    for i in 0..ac {
        if i > 0 { out.push(','); }
        out.append("{\"p\":");
        format(out, st.alerts[i].price);
        out.append(",\"a\":");
        append_bool(out, st.alerts[i].above);
        out.append(",\"symbol\":");
        json::format_string(out, st.alerts[i].symbol[..]);
        out.append(",\"note\":");
        json::format_string(out, st.alerts[i].note[..]);
        out.append(",\"active\":");
        append_bool(out, st.alerts[i].active);
        out.append(",\"triggered\":");
        append_bool(out, st.alerts[i].triggered);
        out.push('}');
    }

    // Embedded drawings JSON array from core drawing codec
    out.append("],\"drawings\":");
    var dbuf: u8[>..] = [];
    kt_draw::serialize_drawings_json(drawings, dbuf);
    out.append(dbuf[..]);
    out.push('}');
}

fn deserialize_workspace_json(raw: const u8[:], st: PersistedState&, drawings: kt_draw::DrawingStore&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let version, version_ok = json::as_i64(json::member(root, "version"));
    if !version_ok || version != 1 || kt_draw::object_fields(root) != 18 { return false; }

    var next = PersistedState { .. };
    let dark, dark_ok = json::as_bool(json::member(root, "dark"));
    if !dark_ok { return false; }
    next.dark_theme = dark;
    let vol, vol_ok = json::as_bool(json::member(root, "vol"));
    if !vol_ok { return false; }
    next.show_volume = vol;
    let vpvr, vpvr_ok = json::as_bool(json::member(root, "vpvr"));
    if !vpvr_ok { return false; }
    next.show_vpvr = vpvr;
    let gv, gv_ok = json::as_bool(json::member(root, "gv"));
    if !gv_ok { return false; }
    next.show_grid_v = gv;
    let gh, gh_ok = json::as_bool(json::member(root, "gh"));
    if !gh_ok { return false; }
    next.show_grid_h = gh;
    let wm, wm_ok = json::as_bool(json::member(root, "wm"));
    if !wm_ok { return false; }
    next.show_watermark = wm;
    let locale, locale_ok = json::as_string(json::member(root, "locale"));
    if !locale_ok || locale.len == 0 || locale.len > 16 { return false; }
    next.locale_code.clear();
    next.locale_code.append(locale);
    let symbol, symbol_ok = json::as_string(json::member(root, "symbol"));
    if !symbol_ok || symbol.len == 0 || symbol.len > 32 { return false; }
    next.active_symbol.clear();
    next.active_symbol.append(symbol);
    let tf, tf_ok = json::as_string(json::member(root, "tf"));
    if !tf_ok || tf.len == 0 || tf.len > 16 { return false; }
    next.active_timeframe.clear();
    next.active_timeframe.append(tf);
    let rows, rows_ok = json::as_i64(json::member(root, "rows"));
    if !rows_ok || rows < 1 || rows > 4 { return false; }
    next.grid_rows = rows as i32;
    let cols, cols_ok = json::as_i64(json::member(root, "cols"));
    if !cols_ok || cols < 1 || cols > 4 { return false; }
    next.grid_cols = cols as i32;
    let style, style_ok = json::as_i64(json::member(root, "style"));
    if !style_ok || style < 0 || style > 12 { return false; }
    next.price_style_ord = style as i32;
    let tz, tz_ok = json::as_i64(json::member(root, "tz"));
    if !tz_ok || tz < 0 || tz > 5 { return false; }
    next.tz_idx = tz as i32;
    let session, session_ok = json::as_i64(json::member(root, "session"));
    if !session_ok || session < 0 || session > 2 { return false; }
    next.session_ord = session as i32;

    let favs = json::member(root, "favs");
    guard favs else { return false; }
    if kt_draw::array_size(favs) < 0 || kt_draw::array_size(favs) > 96 { return false; }
    var fav = favs.first;
    while fav {
        let idx, idx_ok = json::as_i64(fav);
        if !idx_ok || idx < 0 || idx >= 96 || next.fav_drawings[idx] { return false; }
        next.fav_drawings[idx] = true;
        fav .= fav.next;
    }

    let alerts = json::member(root, "alerts");
    guard alerts else { return false; }
    if kt_draw::array_size(alerts) < 0 || kt_draw::array_size(alerts) > 16 { return false; }
    var alert = alerts.first;
    while alert {
        let price, price_ok = json::as_f64(json::member(alert, "p"));
        let above, above_ok = json::as_bool(json::member(alert, "a"));
        if !price_ok || price <= 0.0 || !is_finite(price) || !above_ok { return false; }
        var al = kt_model::PriceAlert { price: price, above: above, .. };
        if kt_draw::object_fields(alert) == 2 {
            // Legacy v1 records omitted the alert symbol and note.
            al.symbol.append(symbol);
            al.note.append("Saved Price Alert");
        } else {
            if kt_draw::object_fields(alert) != 6 { return false; }
            let ticker, ticker_ok = json::as_string(json::member(alert, "symbol"));
            let note, note_ok = json::as_string(json::member(alert, "note"));
            let active, active_ok = json::as_bool(json::member(alert, "active"));
            let triggered, fired_ok = json::as_bool(json::member(alert, "triggered"));
            if !ticker_ok || ticker.len == 0 || ticker.len > 32 || !note_ok || note.len > 64 { return false; }
            if !active_ok || !fired_ok { return false; }
            al.symbol.append(ticker);
            al.note.append(note);
            al.active = active;
            al.triggered = triggered;
        }
        next.alerts[next.alert_count] = al;
        next.alert_count += 1;
        alert .= alert.next;
    }
    if !kt_draw::load_drawings_node(json::member(root, "drawings"), drawings) { return false; }
    st = next;
    true
}

fn save_workspace_atomic(path: const u8[:], st: const PersistedState&, drawings: const kt_draw::DrawingStore&) -> bool {
    if path.len == 0 { return false; }
    var dir: u8[>..] = [];
    if parent_dir_of(path, dir) {
        let _ = make_dir_all(dir[..]);
    }
    var buf: u8[>..] = [];
    serialize_workspace_json(st, drawings, buf);
    write_file_atomic(path, buf[..])
}

fn load_workspace_file(path: const u8[:], st: PersistedState&, drawings: kt_draw::DrawingStore&) -> bool {
    if path.len == 0 || !file_exists(path) { return false; }
    // Even 256 drawings with 16 anchors each and fully escaped labels fit below 1 MiB.
    let size = stat_size(path, true);
    if size <= 0 || size > 1048576 { return false; }
    var raw: u8[>..] = [];
    if !read_file(path, raw) { return false; }
    deserialize_workspace_json(raw[..], st, drawings)
}
