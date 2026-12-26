// KTrade Data — Read-Only External Portfolio Holdings Importer (CSV & JSON) (P5)
// Strictly read-only static snapshot parser — zero exchange API keys or secrets.

namespace kt_data;

import std;
import json;
import math;
import ktrade_core;
import .live_providers;
import .fundamentals;

struct ImportedHolding {
    symbol:    u8[..32] = "",
    qty:       f64 = 0.0,
    avg_entry: f64 = 0.0,
    market_px: f64 = 0.0,
}

fn imported_holding_count_valid(n: i64) -> bool
    ensures valid: result == (n >= 1 && n <= 64)
{
    n >= 1 && n <= 64
}

fn trim_cell(s: const u8[:]) -> const u8[:] {
    var a: i64 = 0; var b = s.len;
    while a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '"') { a += 1; }
    while b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '"') { b -= 1; }
    s[a..b]
}

// Parse CSV holdings: optional header `symbol,qty,avg_entry[,market_px]`
fn parse_holdings_csv(raw: const u8[:], out: ImportedHolding[>..]&) -> bool {
    out.clear();
    var pos: i64 = 0;
    while pos < raw.len && out.len < 64 {
        let start = pos;
        while pos < raw.len && raw[pos] != '\n' { pos += 1; }
        let line = trim_cell(raw[start..pos]);
        if pos < raw.len { pos += 1; }
        if line.len == 0 || line[0] == '#' { continue; }

        let c0, rest1, ok0 = split_once(line, ',');
        if !ok0 { continue; }
        let sym = trim_cell(c0);
        if sym == "symbol" || sym == "SYMBOL" || sym == "ticker" || sym == "TICKER" { continue; }
        let c1, rest2, ok1 = split_once(rest1, ',');
        let qty_s = trim_cell(if ok1 { c1 } else { rest1 });
        let qty, qok = parse_f64_span(qty_s);
        if !qok || !is_finite(qty) || qty <= 0.0 { continue; }

        var avg_e: f64 = 0.0;
        var mpx: f64 = 0.0;
        if ok1 {
            let c2, rest3, ok2 = split_once(rest2, ',');
            let ae, aok = parse_f64_span(trim_cell(if ok2 { c2 } else { rest2 }));
            if aok && is_finite(ae) && ae > 0.0 { avg_e = ae; }
            if ok2 {
                let mp, mok = parse_f64_span(trim_cell(rest3));
                if mok && is_finite(mp) && mp > 0.0 { mpx = mp; }
            }
        }
        if mpx <= 0.0 { mpx = avg_e; }
        if sym.len > 0 && sym.len <= 31 {
            var h = ImportedHolding { qty: qty, avg_entry: avg_e, market_px: mpx, .. };
            for ch in sym {
                var u = ch;
                if u >= 'a' && u <= 'z' { u = u - 32; }
                h.symbol.push(u);
            }
            out.push(h);
        }
    }
    imported_holding_count_valid(out.len)
}

// Parse JSON holdings array: `[{"symbol":"BTCUSDT","qty":0.5,"avgEntry":82000,"marketPx":85000}]`
fn parse_holdings_json(raw: const u8[:], out: ImportedHolding[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let arr_opt = json::member(root, "holdings");
    var it = if arr_opt { arr_opt.first } else { root.first };
    while it && out.len < 64 {
        let sym, sok = json::as_string(json::member(it, "symbol"));
        let qty, qok = json::as_f64(json::member(it, "qty"));
        let ae, aok = json::as_f64(json::member(it, "avgEntry"));
        let mp, mok = json::as_f64(json::member(it, "marketPx"));
        if sok && sym.len > 0 && sym.len <= 31 && qok && is_finite(qty) && qty > 0.0 {
            let avg_v = if aok && ae > 0.0 { ae } else { 0.0 };
            let mpx_v = if mok && mp > 0.0 { mp } else { avg_v };
            var h = ImportedHolding { qty: qty, avg_entry: avg_v, market_px: mpx_v, .. };
            for ch in sym {
                var u = ch;
                if u >= 'a' && u <= 'z' { u = u - 32; }
                h.symbol.push(u);
            }
            out.push(h);
        }
        it .= it.next;
    }
    imported_holding_count_valid(out.len)
}

// Summarize imported holdings -> (total_value_usd, crypto_weight, equity_weight, unrealized_pnl_usd)
fn summarize_imported_holdings(holdings: const ImportedHolding[:]) -> f64, f64, f64, f64 {
    var tot_v: f64 = 0.0;
    var c_v: f64 = 0.0;
    var e_v: f64 = 0.0;
    var upnl: f64 = 0.0;
    for h in holdings {
        let px = if h.market_px > 0.0 { h.market_px } else { h.avg_entry };
        if px <= 0.0 || h.qty <= 0.0 { continue; }
        let val = h.qty * px;
        tot_v += val;
        if extended_sec_cik(h.symbol[..]).len > 0 || h.symbol[..] == "SPY" || h.symbol[..] == "QQQ" {
            e_v += val;
        } else {
            c_v += val;
        }
        if h.avg_entry > 0.0 { upnl += (px - h.avg_entry) * h.qty; }
    }
    if tot_v <= 1e-9 { return 0.0, 0.0, 0.0, 0.0; }
    return tot_v, c_v / tot_v, e_v / tot_v, upnl;
}
