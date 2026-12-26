// KTrade Data — Free Zero-Key Deribit Public Options Chain & DVOL Feed (P4)
// Endpoints (zero API key required):
//   - https://www.deribit.com/api/v2/public/get_book_summary_by_currency?currency=BTC&kind=option
//   - https://www.deribit.com/api/v2/public/get_volatility_index_data

namespace kt_data;

import std;
import json;
import math;
import time;
import ktrade_core;
import .live_providers;
import .multi_asset_providers;

fn deribit_month_num(m3: const u8[:]) -> i64 {
    if m3.len != 3 { return 0; }
    if m3 == "JAN" { return 1; }
    if m3 == "FEB" { return 2; }
    if m3 == "MAR" { return 3; }
    if m3 == "APR" { return 4; }
    if m3 == "MAY" { return 5; }
    if m3 == "JUN" { return 6; }
    if m3 == "JUL" { return 7; }
    if m3 == "AUG" { return 8; }
    if m3 == "SEP" { return 9; }
    if m3 == "OCT" { return 10; }
    if m3 == "NOV" { return 11; }
    if m3 == "DEC" { return 12; }
    0
}

// Parse Deribit date token like "25DEC26" or "5JUN26" -> UTC epoch ms (08:00 UTC expiry).
fn parse_deribit_expiry_ms(tok: const u8[:]) -> i64, bool {
    if tok.len < 6 || tok.len > 7 { return 0, false; }
    let day_len = tok.len - 5;
    let dd, dok = parse_i64_span(tok[0..day_len]);
    let mo = deribit_month_num(tok[day_len..(day_len + 3)]);
    let yy, yok = parse_i64_span(tok[(day_len + 3)..tok.len]);
    if !dok || !yok || mo == 0 || dd < 1 || dd > 31 || yy < 20 || yy > 99 { return 0, false; }
    let ms = ymd_to_epoch_ms(2000 + yy, mo, dd);
    if ms <= 0 { return 0, false; }
    return ms + 8 * 3600000, true;
}

// Parse Deribit option instrument name e.g. "BTC-25DEC26-90000-C" -> (expiry_ms, strike, is_call, ok)
fn parse_deribit_instrument_name(name: const u8[:]) -> i64, f64, bool, bool {
    var d0: i64 = -1; var d1: i64 = -1; var d2: i64 = -1;
    for i in 0..name.len {
        if name[i] == '-' {
            if d0 < 0 { d0 = i; }
            else if d1 < 0 { d1 = i; }
            else if d2 < 0 { d2 = i; }
        }
    }
    if d0 <= 0 || d1 <= d0 + 1 || d2 <= d1 + 1 || d2 + 1 >= name.len { return 0, 0.0, true, false; }
    let exp_ms, eok = parse_deribit_expiry_ms(name[(d0 + 1)..d1]);
    let strike, sok = parse_f64_span(name[(d1 + 1)..d2]);
    let cp = name[d2 + 1];
    if !eok || !sok || strike <= 0.0 || (cp != 'C' && cp != 'P') { return 0, 0.0, true, false; }
    return exp_ms, strike, cp == 'C', true;
}

// Parse Deribit public/get_book_summary_by_currency JSON into OptionContract array.
fn parse_deribit_book_summary_json(
    raw: const u8[:],
    spot_out: f64&,
    out: kt_options::OptionContract[>..]&,
) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let res = json::member(root, "result");
    guard res else { return false; }

    var item = res.first;
    var spot_acc: f64 = 0.0;
    while item && out.len < 512 {
        let iname, nok = json::as_string(json::member(item, "instrument_name"));
        let upx, uok = json::as_f64(json::member(item, "underlying_price"));
        let oi, oiok = json::as_f64(json::member(item, "open_interest"));
        let miv, ivok = json::as_f64(json::member(item, "mark_iv"));
        let mpx, mpok = json::as_f64(json::member(item, "mark_price"));
        if nok && uok && upx > 0.0 {
            if spot_acc <= 0.0 { spot_acc = upx; }
            let exp_ms, strike, is_call, pok = parse_deribit_instrument_name(iname);
            if pok && oiok && oi > 0.0 {
                // Focus within 45%..180% of spot so strike table stays clean & fast
                if strike >= upx * 0.45 && strike <= upx * 1.80 {
                    let iv_dec = if ivok && miv > 0.0 { miv / 100.0 } else { 0.0 };
                    let usd_px = if mpok && mpx > 0.0 { mpx * upx } else { 0.0 };
                    out.push(kt_options::OptionContract {
                        strike: strike,
                        expiry_ms: exp_ms,
                        is_call: is_call,
                        mark_price: usd_px,
                        mark_iv: iv_dec,
                        open_int: oi,
                        ..
                    });
                }
            }
        }
        item .= item.next;
    }
    if spot_acc > 0.0 { spot_out = spot_acc; }
    out.len > 0
}

fn parse_deribit_dvol_json(raw: const u8[:]) -> f64, bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return 0.0, false; }
    let res = json::member(root, "result");
    let data = json::member(res, "data");
    guard data else { return 0.0, false; }
    var last_c: f64 = 0.0;
    var ok_any = false;
    var row = data.first;
    while row {
        var col = row.first;
        var ci: i64 = 0;
        while col {
            if ci == 4 {
                let v, vok = json::as_f64(col);
                if vok && v > 0.0 { last_c = v; ok_any = true; }
            }
            col .= col.next;
            ci += 1;
        }
        row .= row.next;
    }
    return last_c, ok_any;
}

fn fetch_deribit_option_chain(
    currency: const u8[:],
    spot_out: f64&,
    dvol_out: f64&,
    out: kt_options::OptionContract[>..]&,
    err: u8[>..]&,
) -> bool {
    out.clear();
    err.clear();
    dvol_out = 0.0;
    if currency != "BTC" && currency != "ETH" {
        err.append("Deribit public options support BTC and ETH");
        return false;
    }
    var url: u8[>..] = [];
    url.append("https://www.deribit.com/api/v2/public/get_book_summary_by_currency?currency=");
    url.append(currency);
    url.append("&kind=option");
    var body: u8[>..] = [];
    if !http_get_with_ua(url[..], "KTrade/0.1 (Kense)", body, err) { return false; }
    if !parse_deribit_book_summary_json(body[..], spot_out, out) {
        err.append("Deribit option chain JSON empty");
        return false;
    }
    // Optional best-effort DVOL fetch
    let now_ms = time::wall_ns() / 1000000;
    let start_ms = max(0, now_ms - 86400000);
    var vurl: u8[>..] = [];
    vurl.append("https://www.deribit.com/api/v2/public/get_volatility_index_data?currency=");
    vurl.append(currency);
    vurl.append("&start_timestamp="); format(vurl, start_ms);
    vurl.append("&end_timestamp="); format(vurl, now_ms);
    vurl.append("&resolution=3600");
    var vbody: u8[>..] = [];
    var verr: u8[>..] = [];
    if http_get_with_ua(vurl[..], "KTrade/0.1 (Kense)", vbody, verr) {
        let dv, dok = parse_deribit_dvol_json(vbody[..]);
        if dok { dvol_out = dv; }
    }
    true
}

// Deterministic calibrated BSM option chain fallback for demo mode & non-Deribit assets.
fn generate_synthetic_option_chain(
    spot: f64,
    ann_vol: f64,
    now_ms: i64,
    out: kt_options::OptionContract[>..]&,
) {
    out.clear();
    let s = if spot > 0.0 { spot } else { 100.0 };
    let v0 = clamp(ann_vol, 0.15, 1.50);
    let exp_ms = now_ms + 30 * 86400000;
    let t_yr = 30.0 / 365.0;
    for i in -5..6 {
        let mult = 1.0 + i * 0.04;
        let k = s * mult;
        let wing = abs(i) * 0.018;
        let skew = if i < 0 { abs(i) * 0.012 } else { -i * 0.004 };
        let c_iv = clamp(v0 + wing + skew * 0.5, 0.10, 2.50);
        let p_iv = clamp(v0 + wing + skew + 0.015, 0.10, 2.50);
        let gc = kt_options::bsm_price_and_greeks(s, k, t_yr, 0.045, c_iv, true);
        let gp = kt_options::bsm_price_and_greeks(s, k, t_yr, 0.045, p_iv, false);
        let call_oi = max(20.0, 260.0 + i * 48.0 - abs(i) * 22.0);
        let put_oi  = max(20.0, 290.0 - i * 54.0 - abs(i) * 18.0);
        out.push(kt_options::OptionContract {
            strike: k, expiry_ms: exp_ms, is_call: true,
            mark_price: gc.price, mark_iv: c_iv, open_int: call_oi, ..
        });
        out.push(kt_options::OptionContract {
            strike: k, expiry_ms: exp_ms, is_call: false,
            mark_price: gp.price, mark_iv: p_iv, open_int: put_oi, ..
        });
    }
}

fn option_currency_for_symbol(symbol: const u8[:]) -> const u8[:] {
    if starts_with_icase(symbol, "BTC") { return "BTC"; }
    if starts_with_icase(symbol, "ETH") { return "ETH"; }
    ""
}

fn starts_with_icase(s: const u8[:], pfx: const u8[:]) -> bool {
    if s.len < pfx.len { return false; }
    for i in 0..pfx.len {
        var a = s[i]; var b = pfx[i];
        if a >= 'a' && a <= 'z' { a = a - 32; }
        if b >= 'a' && b <= 'z' { b = b - 32; }
        if a != b { return false; }
    }
    true
}

// Unified Option Surface loader: live Deribit for BTC/ETH when `live`, else calibrated BSM chain.
fn load_option_surface(
    symbol: const u8[:],
    spot_hint: f64,
    ann_vol_hint: f64,
    live: bool,
    now_ms: i64,
    out: kt_options::OptionSurfaceSummary&,
    src_out: u8[>..]&,
) {
    src_out.clear();
    var cts: kt_options::OptionContract[>..] = [];
    var spot = if spot_hint > 0.0 { spot_hint } else { 85000.0 };
    var dvol = clamp(ann_vol_hint * 100.0, 15.0, 150.0);
    let ccy = option_currency_for_symbol(symbol);
    let ul: const u8[:] = if ccy.len > 0 { ccy } else { symbol };

    if live && ccy.len > 0 {
        var err: u8[>..] = [];
        var live_spot = spot;
        var live_dvol = 0.0;
        if fetch_deribit_option_chain(ccy, live_spot, live_dvol, cts, err) && cts.len > 0 {
            spot = live_spot;
            if live_dvol > 0.0 { dvol = live_dvol; }
            src_out.append("DERIBIT LIVE");
            kt_options::analyze_option_chain(ul, spot, dvol, now_ms, 0.045, cts[..], out);
            return;
        }
    }
    generate_synthetic_option_chain(spot, clamp(ann_vol_hint, 0.20, 1.20), now_ms, cts);
    src_out.append("BSM SYNTHETIC");
    kt_options::analyze_option_chain(ul, spot, dvol, now_ms, 0.045, cts[..], out);
}
