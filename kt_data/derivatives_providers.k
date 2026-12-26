// KTrade Data — Free Public Derivatives Microstructure Providers
// Zero-API-key Funding Rate, Open Interest, Mark/Oracle Basis & Long/Short Ratio
// from Hyperliquid (`api.hyperliquid.xyz/info`) and Binance Futures (`fapi.binance.com`).

namespace kt_data;

import std;
import json;
import math;
import time;
import ktrade_core;
import .live_providers;

// Extract clean Hyperliquid coin ticker ("BTCUSDT.P" / "BTC-PERP" / "BTCUSDT" -> "BTC")
fn extract_perp_coin(symbol: const u8[:], out: u8[>..]&) {
    out.clear();
    if ends_with(symbol, "-PERP") {
        out.append(symbol[0..(symbol.len - 5)]);
    } else if ends_with(symbol, "USDT.P") {
        out.append(symbol[0..(symbol.len - 6)]);
    } else if ends_with(symbol, "USDT") {
        out.append(symbol[0..(symbol.len - 4)]);
    } else if ends_with(symbol, "-USD") {
        out.append(symbol[0..(symbol.len - 4)]);
    } else {
        out.append(symbol);
    }
}

fn read_json_f64_any(node: json::Node?, key: const u8[:]) -> f64, bool {
    let m = json::member(node, key);
    guard m else { return 0.0, false; }
    let fv, fok = json::as_f64(m);
    if fok && is_finite(fv) { return fv, true; }
    let sv, sok = json::as_string(m);
    if sok { return parse_f64_span(sv); }
    return 0.0, false;
}

// Parse Hyperliquid `{"type":"fundingHistory"}` JSON array
fn parse_hyperliquid_funding_json(raw: const u8[:], out: kt_model::DerivativePoint[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    var item = root.first;
    while item {
        let ts, tok = json::as_i64(json::member(item, "time"));
        let fr, frok = read_json_f64_any(item, "fundingRate");
        let prem, pok = read_json_f64_any(item, "premium");
        if tok && frok && ts > 0 {
            out.push(kt_model::DerivativePoint {
                time_ms:      ts,
                funding_rate: fr,
                basis_bps:    if pok { prem * 10000.0 } else { 0.0 },
                ..
            });
        }
        item .= item.next;
    }
    out.len > 0
}

// Parse Hyperliquid `{"type":"metaAndAssetCtxs"}` response for one coin's live OI/Funding/Mark/Oracle/Basis
fn parse_hyperliquid_meta_ctx_json(raw: const u8[:], coin: const u8[:], snap_out: kt_model::DerivativePoint&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let meta = root.first;
    guard meta else { return false; }
    let ctxs = meta.next;
    guard ctxs else { return false; }
    let uni = json::member(meta, "universe");
    guard uni else { return false; }

    var target_idx: i64 = -1;
    var idx: i64 = 0;
    var u = uni.first;
    while u {
        let nm, nok = json::as_string(json::member(u, "name"));
        if nok && nm == coin {
            target_idx = idx;
            break;
        }
        idx += 1;
        u .= u.next;
    }
    if target_idx < 0 { return false; }

    var c = ctxs.first;
    var ci: i64 = 0;
    while c && ci < target_idx {
        ci += 1;
        c .= c.next;
    }
    guard c else { return false; }

    let fr, frok = read_json_f64_any(c, "funding");
    let oi, oiok = read_json_f64_any(c, "openInterest");
    let mk, mkok = read_json_f64_any(c, "markPx");
    let oc, ocok = read_json_f64_any(c, "oraclePx");
    let pr, prok = read_json_f64_any(c, "premium");
    if !frok && !oiok && !mkok { return false; }

    let basis = if prok { pr * 10000.0 }
                else if mkok && ocok && oc > 1e-12 { ((mk - oc) / oc) * 10000.0 }
                else { 0.0 };
    snap_out = kt_model::DerivativePoint {
        time_ms:          time::wall_ns() / 1000000,
        funding_rate:     if frok { fr } else { 0.0 },
        open_interest:    if oiok { oi } else { 0.0 },
        mark_price:       if mkok { mk } else { 0.0 },
        oracle_price:     if ocok { oc } else { 0.0 },
        basis_bps:        basis,
        long_short_ratio: 0.0,
    };
    true
}

// Parse Binance Futures `/fapi/v1/fundingRate` JSON array
fn parse_binance_funding_json(raw: const u8[:], out: kt_model::DerivativePoint[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    var item = root.first;
    while item {
        let ts, tok = json::as_i64(json::member(item, "fundingTime"));
        let fr, frok = read_json_f64_any(item, "fundingRate");
        let mk, mkok = read_json_f64_any(item, "markPrice");
        if tok && frok && ts > 0 {
            out.push(kt_model::DerivativePoint {
                time_ms:      ts,
                funding_rate: fr,
                mark_price:   if mkok { mk } else { 0.0 },
                ..
            });
        }
        item .= item.next;
    }
    out.len > 0
}

// Parse Binance Futures `/futures/data/openInterestHist` JSON array
fn parse_binance_oi_json(raw: const u8[:], out: kt_model::DerivativePoint[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    var item = root.first;
    while item {
        let ts, tok = json::as_i64(json::member(item, "timestamp"));
        let oi, oiok = read_json_f64_any(item, "sumOpenInterest");
        if tok && oiok && ts > 0 {
            out.push(kt_model::DerivativePoint {
                time_ms:       ts,
                open_interest: oi,
                ..
            });
        }
        item .= item.next;
    }
    out.len > 0
}

fn fetch_hyperliquid_funding_history(symbol: const u8[:], hours: i64, out: kt_model::DerivativePoint[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    var coin: u8[>..] = [];
    extract_perp_coin(symbol, coin);
    let now_ms = time::wall_ns() / 1000000;
    let start_ms = now_ms - clamp(hours, 1, 720) * 3600000;
    var req: u8[>..] = [];
    req.append("{\"type\":\"fundingHistory\",\"coin\":\"");
    req.append(coin[..]);
    req.append("\",\"startTime\":");
    format(req, start_ms);
    req.push('}');
    var body: u8[>..] = [];
    if !http_fetch("POST", "https://api.hyperliquid.xyz/info", req[..], body, err) { return false; }
    parse_hyperliquid_funding_json(body[..], out)
}

fn fetch_hyperliquid_asset_ctx(symbol: const u8[:], snap_out: kt_model::DerivativePoint&, err: u8[>..]&) -> bool {
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    var coin: u8[>..] = [];
    extract_perp_coin(symbol, coin);
    var body: u8[>..] = [];
    if !http_fetch("POST", "https://api.hyperliquid.xyz/info", "{\"type\":\"metaAndAssetCtxs\"}", body, err) {
        return false;
    }
    parse_hyperliquid_meta_ctx_json(body[..], coin[..], snap_out)
}

fn fetch_binance_funding_history(symbol: const u8[:], limit: i64, out: kt_model::DerivativePoint[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    let ticker = if ends_with(symbol, ".P") { symbol[0..(symbol.len - 2)] } else { symbol };
    var url: u8[>..] = [];
    url.append("https://fapi.binance.com/fapi/v1/fundingRate?symbol=");
    url.append(ticker);
    url.append("&limit=");
    format(url, clamp(limit, 1, 100));
    var body: u8[>..] = [];
    if !http_fetch("GET", url[..], "", body, err) { return false; }
    parse_binance_funding_json(body[..], out)
}

// Unified derivatives fetcher: queries Hyperliquid globally (zero geo-block) or Binance Futures `.P`
// with automatic Hyperliquid fallback when `fapi.binance.com` is geo-restricted.
fn fetch_derivatives_snapshot(
    symbol: const u8[:],
    snap_out: kt_model::DerivativePoint&,
    history_out: kt_model::DerivativePoint[>..]&,
    source_out: u8[>..]&,
    err: u8[>..]&,
) -> bool {
    history_out.clear();
    source_out.clear();
    err.clear();
    if ends_with(symbol, ".P") {
        var berr: u8[>..] = [];
        if fetch_binance_funding_history(symbol, 24, history_out, berr) && history_out.len > 0 {
            snap_out = history_out[history_out.len - 1];
            source_out.append("BINANCE FUTURES");
            return true;
        }
    }
    if fetch_hyperliquid_asset_ctx(symbol, snap_out, err) {
        var herr: u8[>..] = [];
        let _ = fetch_hyperliquid_funding_history(symbol, 24, history_out, herr);
        source_out.append("HYPERLIQUID PERP");
        return true;
    }
    source_out.append("UNAVAILABLE");
    false
}
