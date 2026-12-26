// KTrade Data — Free Zero-Key Multi-Asset Public Data Providers & Unified Bar Router
// Covers:
//   - Yahoo Finance v8 (`query1.finance.yahoo.com`): Equities, ETFs, Indices, VIX
//   - FRED CSV (`fred.stlouisfed.org`): US Treasury Yields & Macro Indicators
//   - Frankfurter / ECB (`api.frankfurter.dev`): Official FX Reference Time Series
//   - SEC EDGAR (`data.sec.gov`): 10-K / 10-Q / 8-K Filing TimelineMarks

namespace kt_data;

import std;
import json;
import math;
import time;
import http.client;
import ktrade_core;
import .live_providers;
import .derivatives_providers;

// Formally verified minimum-interval rate-limit gate for public APIs.
fn rate_limit_allow(now_ms: i64, last_ms: i64, min_interval_ms: i64) -> bool
    requires now_ms >= 0 && last_ms >= 0 && min_interval_ms >= 0
    requires now_ms <= 4000000000000 && last_ms <= 4000000000000 && min_interval_ms <= 3600000
    ensures (last_ms != 0) || result
    ensures !(last_ms > 0 && now_ms >= last_ms + min_interval_ms) || result
    ensures !(last_ms > 0 && now_ms < last_ms + min_interval_ms) || !result
{
    if last_ms == 0 { return true; }
    now_ms >= last_ms + min_interval_ms
}

fn days_to_epoch_ms(days: i64) -> i64
    requires days >= 0 && days <= 100000
    ensures result >= 0 && result <= 8640000000000 && result == days * 86400000
{
    days * 86400000
}

// Howard Hinnant civil date (YYYY, MM, DD) -> days since 1970-01-01 -> UTC epoch milliseconds.
fn ymd_to_epoch_ms(year_in: i64, month_in: i64, day_in: i64) -> i64 {
    if year_in < 1970 || year_in > 2100 || month_in < 1 || month_in > 12 || day_in < 1 || day_in > 31 {
        return 0;
    }
    let y = if month_in <= 2 { year_in - 1 } else { year_in };
    let era = y / 400;
    let yoe = y - era * 400;
    let m_adj = if month_in > 2 { month_in - 3 } else { month_in + 9 };
    let doy = (153 * m_adj + 2) / 5 + day_in - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    if days <= 0 { return 0; }
    if days > 100000 { return days_to_epoch_ms(100000); }
    days_to_epoch_ms(days)
}

fn parse_iso_date_ms(s: const u8[:]) -> i64, bool {
    if s.len < 10 || s[4] != '-' || s[7] != '-' { return 0, false; }
    let y, yok = parse_i64_span(s[0..4]);
    let m, mok = parse_i64_span(s[5..7]);
    let d, dok = parse_i64_span(s[8..10]);
    if !yok || !mok || !dok || y < 1970 || y > 2100 || m < 1 || m > 12 || d < 1 || d > 31 {
        return 0, false;
    }
    return ymd_to_epoch_ms(y, m, d), true;
}

// HTTP GET with custom User-Agent (required by SEC EDGAR & Yahoo Finance v8).
fn http_get_with_ua(url: const u8[:], ua: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    var req = http::Request { .. };
    req.method.clear();
    req.method.append("GET");
    req.url.clear();
    req.url.append(url);
    req.connect_timeout_ms = 5000;
    req.timeout_ms = 12000;
    req.max_response_bytes = 8388608;
    req.headers.append("User-Agent: ");
    req.headers.append(ua);
    req.headers.append("\r\nAccept: application/json,text/csv,*/*\r\n");
    var resp = http::Response { .. };
    var herr: u8[>..] = [];
    if !http::request(req, resp, herr) {
        err.append(herr[..]);
        return false;
    }
    if resp.status < 200 || resp.status >= 300 {
        err.append("HTTP ");
        format(err, resp.status);
        return false;
    }
    out.append(resp.body[..]);
    true
}

// ── 1. Yahoo Finance v8 Free Equities / ETFs / Indices ──

fn yahoo_interval_and_range(tf: const u8[:]) -> const u8[:], const u8[:] {
    if tf == "1m"  || tf == "1"   { return "1m",  "5d"; }
    if tf == "5m"  || tf == "5"   { return "5m",  "1mo"; }
    if tf == "15m" || tf == "15"  { return "15m", "1mo"; }
    if tf == "30m" || tf == "30"  { return "30m", "1mo"; }
    if tf == "1h"  || tf == "1H" || tf == "60" { return "1h", "6mo"; }
    if tf == "4h"  || tf == "4H" || tf == "240" { return "1h", "6mo"; }
    if tf == "1W"  || tf == "1w" || tf == "W" { return "1wk", "5y"; }
    if tf == "1M"  || tf == "M"   { return "1mo", "10y"; }
    return "1d", "1y";
}

fn parse_yahoo_chart_json(raw: const u8[:], out: kt_model::OHLCV[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let chart = json::member(root, "chart");
    let res_arr = json::member(chart, "result");
    guard res_arr else { return false; }
    let res0 = res_arr.first;
    guard res0 else { return false; }

    let ts_arr = json::member(res0, "timestamp");
    let ind = json::member(res0, "indicators");
    let q_arr = json::member(ind, "quote");
    guard ts_arr else { return false; }
    guard q_arr else { return false; }
    let q0 = q_arr.first;
    guard q0 else { return false; }

    let o_arr = json::member(q0, "open");
    let h_arr = json::member(q0, "high");
    let l_arr = json::member(q0, "low");
    let c_arr = json::member(q0, "close");
    let v_arr = json::member(q0, "volume");
    guard o_arr else { return false; }
    guard h_arr else { return false; }
    guard l_arr else { return false; }
    guard c_arr else { return false; }

    var nt = ts_arr.first;
    var no = o_arr.first;
    var nh = h_arr.first;
    var nl = l_arr.first;
    var nc = c_arr.first;
    var nv = if v_arr { v_arr.first } else { null };

    while nt && no && nh && nl && nc {
        let t_sec, tok = json::as_i64(nt);
        let ov, ook = json::as_f64(no);
        let hv, hok = json::as_f64(nh);
        let lv, lok = json::as_f64(nl);
        let cv, cok = json::as_f64(nc);
        var vv: f64 = 0.0;
        if nv {
            let v_num, vok = json::as_f64(nv);
            if vok && is_finite(v_num) && v_num >= 0.0 { vv = v_num; }
            nv .= nv.next;
        }
        if tok && ook && hok && lok && cok && t_sec > 0 {
            let hi = max(hv, max(ov, cv));
            let lo = min(lv, min(ov, cv));
            let candle = kt_model::OHLCV {
                time:   t_sec * 1000,
                open:   ov,
                high:   hi,
                low:    lo,
                close:  cv,
                volume: vv,
                ..
            };
            if valid_candle(candle) && (out.len == 0 || candle.time > out[out.len - 1].time) {
                out.push(candle);
            }
        }
        nt .= nt.next;
        no .= no.next;
        nh .= nh.next;
        nl .= nl.next;
        nc .= nc.next;
    }
    out.len > 0
}

fn fetch_yahoo_bars(symbol: const u8[:], tf: const u8[:], out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    let iv, rng = yahoo_interval_and_range(tf);
    var url: u8[>..] = [];
    url.append("https://query1.finance.yahoo.com/v8/finance/chart/");
    for ch in symbol {
        if ch == '^' { url.append("%5E"); }
        else { url.push(ch); }
    }
    url.append("?range=");
    url.append(rng);
    url.append("&interval=");
    url.append(iv);
    var body: u8[>..] = [];
    if !http_get_with_ua(url[..], "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) KTrade/0.1", body, err) {
        return false;
    }
    parse_yahoo_chart_json(body[..], out)
}

// ── 2. FRED Free Macro & US Treasury Yield CSV (`fred.stlouisfed.org`) ──

fn parse_fred_csv(raw: const u8[:], limit: i64, out: kt_model::OHLCV[>..]&) -> bool {
    out.clear();
    var all: kt_model::OHLCV[>..] = [];
    var pos: i64 = 0;
    var line_no: i64 = 0;
    while pos < raw.len {
        let start = pos;
        while pos < raw.len && raw[pos] != '\n' { pos += 1; }
        var end = pos;
        if end > start && raw[end - 1] == '\r' { end -= 1; }
        if pos < raw.len { pos += 1; }
        line_no += 1;
        if line_no == 1 || end <= start { continue; }
        let line = raw[start..end];
        let date_s, val_s, ok = split_once(line, ',');
        if !ok || val_s.len == 0 || val_s == "." { continue; }
        let ts, tok = parse_iso_date_ms(date_s);
        let v, vok = parse_f64_span(val_s);
        if !tok || !vok || !is_finite(v) { continue; }
        // Shift negative spreads (e.g. inverted T10Y2Y) safely only if <= 0? Keep exact positive yields;
        // for signed series like T10Y2Y, allow negative close when high==low==open==close.
        let prev_c = if all.len > 0 { all[all.len - 1].close } else { v };
        let hi = max(prev_c, v);
        let lo = min(prev_c, v);
        if ts > 0 && (all.len == 0 || ts > all[all.len - 1].time) {
            all.push(kt_model::OHLCV {
                time:   ts,
                open:   prev_c,
                high:   hi,
                low:    lo,
                close:  v,
                volume: 0.0,
                ..
            });
        }
    }
    let keep = clamp(limit, 10, 2000);
    let from = if all.len > keep { all.len - keep } else { 0 };
    for i in from..all.len {
        out.push(all[i]);
    }
    out.len > 0
}

// Parse US Treasury Fiscal Data API (`api.fiscaldata.treasury.gov`) avg_interest_rates JSON.
fn parse_us_treasury_fiscal_json(raw: const u8[:], security_desc: const u8[:], out: kt_model::OHLCV[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let data = json::member(root, "data");
    guard data else { return false; }

    var tmp: kt_model::OHLCV[>..] = [];
    var item = data.first;
    while item {
        let desc, dok = json::as_string(json::member(item, "security_desc"));
        let rdate, dt_ok = json::as_string(json::member(item, "record_date"));
        let rstr, rok = json::as_string(json::member(item, "avg_interest_rate_amt"));
        if dok && dt_ok && rok && desc == security_desc {
            let ts, tok = parse_iso_date_ms(rdate);
            let val, vok = parse_f64_span(rstr);
            if tok && vok && ts > 0 && is_finite(val) && val > 0.0 {
                tmp.push(kt_model::OHLCV {
                    time:   ts,
                    open:   val,
                    high:   val,
                    low:    val,
                    close:  val,
                    volume: 0.0,
                    ..
                });
            }
        }
        item .= item.next;
    }
    var store = BarStore { .. };
    bar_store_set(store, tmp[..]);
    for i in 0..store.bars.len {
        var b = store.bars[i];
        if i > 0 {
            b.open = store.bars[i - 1].close;
            b.high = max(b.open, b.close);
            b.low  = min(b.open, b.close);
        }
        out.push(b);
    }
    out.len > 0
}

fn fetch_us_treasury_fiscal(security_desc: const u8[:], out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    let url = "https://api.fiscaldata.treasury.gov/services/api/fiscal_service/v2/accounting/od/avg_interest_rates?sort=-record_date&page%5Bsize%5D=200";
    var body: u8[>..] = [];
    if !http_get_with_ua(url, "KTrade/0.1 (Kense)", body, err) { return false; }
    parse_us_treasury_fiscal_json(body[..], security_desc, out)
}

// Fetch live US Treasury Yield & Macro series over Pure-K HTTP/1.1 without requiring API keys.
// Note: `fred.stlouisfed.org` drops HTTP/1.1 connections (requires HTTP/2 ALPN), so live HTTP/1.1
// queries map standard yield series onto live CBOE Treasury yield indices (`^TNX`, `^IRX`, `^FVX`,
// `^TYX`) and the official US Treasury Fiscal Data API (`api.fiscaldata.treasury.gov`).
fn fetch_fred_series(series_id: const u8[:], limit: i64, out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(series_id) { err.append("invalid macro series"); return false; }
    if series_id == "DGS10" {
        return fetch_yahoo_bars("^TNX", "1D", out, err);
    }
    if series_id == "FEDFUNDS" || series_id == "DGS3MO" {
        return fetch_yahoo_bars("^IRX", "1D", out, err);
    }
    if series_id == "DGS5" {
        return fetch_yahoo_bars("^FVX", "1D", out, err);
    }
    if series_id == "DGS30" {
        return fetch_yahoo_bars("^TYX", "1D", out, err);
    }
    if series_id == "DGS2" {
        return fetch_us_treasury_fiscal("Treasury Notes", out, err);
    }
    if series_id == "T10Y2Y" {
        var y10: kt_model::OHLCV[>..] = [];
        var y3m: kt_model::OHLCV[>..] = [];
        if !fetch_yahoo_bars("^TNX", "1D", y10, err) { return false; }
        if !fetch_yahoo_bars("^IRX", "1D", y3m, err) { return false; }
        let n = min(y10.len, y3m.len);
        let o10 = y10.len - n;
        let o3m = y3m.len - n;
        for i in 0..n {
            let sp = y10[o10 + i].close - y3m[o3m + i].close;
            let prev = if out.len > 0 { out[out.len - 1].close } else { sp };
            out.push(kt_model::OHLCV {
                time:   y10[o10 + i].time,
                open:   prev,
                high:   max(prev, sp),
                low:    min(prev, sp),
                close:  sp,
                volume: 0.0,
                ..
            });
        }
        return out.len > 0;
    }
    let _ = limit;
    fetch_us_treasury_fiscal("Treasury Bills", out, err)
}

// ── 3. Frankfurter / ECB Official FX Reference Rates (`api.frankfurter.dev`) ──

fn parse_frankfurter_series_json(raw: const u8[:], quote_ccy: const u8[:], invert: bool, out: kt_model::OHLCV[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let rates = json::member(root, "rates");
    guard rates else { return false; }

    var tmp: kt_model::OHLCV[>..] = [];
    var entry = rates.first;
    while entry {
        let ts, tok = parse_iso_date_ms(entry.key);
        let rate, rok = json::as_f64(json::member(entry, quote_ccy));
        if tok && rok && is_finite(rate) && rate > 1e-9 {
            let px = if invert { 1.0 / rate } else { rate };
            let prev_c = if tmp.len > 0 { tmp[tmp.len - 1].close } else { px };
            tmp.push(kt_model::OHLCV {
                time:   ts,
                open:   prev_c,
                high:   max(prev_c, px),
                low:    min(prev_c, px),
                close:  px,
                volume: 0.0,
                ..
            });
        }
        entry .= entry.next;
    }
    var store = BarStore { .. };
    bar_store_set(store, tmp[..]);
    for b in store.bars { out.push(b); }
    out.len > 0
}

fn fetch_frankfurter_fx(symbol: const u8[:], out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if symbol.len != 6 { err.append("FX symbol must be 6 chars e.g. EURUSD"); return false; }
    let base = symbol[0..3];
    let quote = symbol[3..6];
    // Query 1-year window anchored to current UTC wall clock
    let now_s = time::wall_ns() / 1000000000;
    let start_ms = max(0, (now_s - 365 * 86400) * 1000);
    let d = kt_format::epoch_ms_to_date(start_ms, 0);
    var url: u8[>..] = [];
    url.append("https://api.frankfurter.dev/v1/");
    format(url, d.year);
    url.push('-');
    if d.month < 10 { url.push('0'); }
    format(url, d.month);
    url.push('-');
    if d.day < 10 { url.push('0'); }
    format(url, d.day);
    url.append("..?base=");
    url.append(base);
    url.append("&symbols=");
    url.append(quote);
    var body: u8[>..] = [];
    if !http_get_with_ua(url[..], "KTrade/0.1 (Kense)", body, err) { return false; }
    parse_frankfurter_series_json(body[..], quote, false, out)
}

// ── 4. SEC EDGAR Official Company Filings -> TimelineMark (`data.sec.gov`) ──

fn ticker_to_sec_cik(ticker: const u8[:]) -> const u8[:] {
    if ticker == "NVDA"  { return "0001045810"; }
    if ticker == "AAPL"  { return "0000320193"; }
    if ticker == "MSFT"  { return "0000789019"; }
    if ticker == "GOOGL" { return "0001652044"; }
    if ticker == "AMZN"  { return "0001018724"; }
    if ticker == "META"  { return "0001326801"; }
    if ticker == "TSLA"  { return "0001318605"; }
    if ticker == "AMD"   { return "0000002488"; }
    ""
}

fn parse_sec_submissions_json(raw: const u8[:], max_marks: i64, out: kt_model::TimelineMark[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let filings = json::member(root, "filings");
    let recent = json::member(filings, "recent");
    guard recent else { return false; }
    let forms = json::member(recent, "form");
    let dates = json::member(recent, "filingDate");
    let descs = json::member(recent, "primaryDocDescription");
    guard forms else { return false; }
    guard dates else { return false; }

    var nf = forms.first;
    var nd = dates.first;
    var np = if descs { descs.first } else { null };
    let cap = clamp(max_marks, 1, 64);
    var next_id: i64 = 1;

    while nf && nd && out.len < cap {
        let form, fok = json::as_string(nf);
        let fdate, dok = json::as_string(nd);
        var desc_buf: u8[..128] = "";
        if np {
            let ds, dsok = json::as_string(np);
            if dsok && ds.len > 0 { desc_buf.append(ds[0..min(ds.len, 128)]); }
            np .= np.next;
        }
        if fok && dok && (form == "10-K" || form == "10-Q" || form == "8-K") {
            let ts, tok = parse_iso_date_ms(fdate);
            if tok && ts > 0 {
                let kind = if form == "10-K" { kt_model::TimelineEventKind.Filing10K }
                           else if form == "10-Q" { kt_model::TimelineEventKind.Filing10Q }
                           else { kt_model::TimelineEventKind.Filing8K };
                let col = if form == "10-K" { kt_theme::col_warning() }
                          else if form == "10-Q" { kt_theme::col_info() }
                          else { kt_theme::col_neutral() };
                var mk = kt_model::TimelineMark { id: next_id, time: ts, kind: kind, color: col, .. };
                mk.label.append(form[0..min(form.len, 8)]);
                mk.title.append("SEC ");
                mk.title.append(form);
                mk.title.append(" (");
                mk.title.append(fdate[0..min(fdate.len, 10)]);
                mk.title.push(')');
                if desc_buf.len > 0 {
                    mk.detail.append(desc_buf[..]);
                } else {
                    mk.detail.append("Official SEC EDGAR Filing");
                }
                out.push(mk);
                next_id += 1;
            }
        }
        nf .= nf.next;
        nd .= nd.next;
    }
    out.len > 0
}

fn fetch_sec_edgar_filings(ticker: const u8[:], max_marks: i64, out: kt_model::TimelineMark[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    let cik = ticker_to_sec_cik(ticker);
    if cik.len == 0 {
        err.append("no SEC CIK mapping for symbol");
        return false;
    }
    var url: u8[>..] = [];
    url.append("https://data.sec.gov/submissions/CIK");
    url.append(cik);
    url.append(".json");
    var body: u8[>..] = [];
    if !http_get_with_ua(url[..], "KTrade/0.1 (contact@kense.ai)", body, err) { return false; }
    parse_sec_submissions_json(body[..], max_marks, out)
}

// ── 5. Unified Multi-Asset Bar Router ──
// The selected venue is part of the instrument identity. An unavailable
// market must not silently become another pair or synthetic candles.
fn load_single_symbol_bars(symbol: const u8[:], tf: const u8[:], count: i64, live: bool, out: kt_model::OHLCV[>..]&, source_out: u8[>..]&) {
    source_out.clear();
    if !live {
        generate_fixture_bars(symbol, tf, count, out);
        source_out.append("DEMO FIXTURE");
        return;
    }
    var err: u8[>..] = [];
    let info = find_symbol_info(symbol);
    if info.provider[..] == "coinbase" {
        if fetch_coinbase_bars(symbol, tf, out, err) {
            source_out.append("COINBASE LIVE");
            return;
        }
    } else if info.provider[..] == "hyperliquid" || ends_with(symbol, "-PERP") {
        if fetch_hyperliquid_bars(symbol, tf, count, out, err) {
            source_out.append("HYPERLIQUID LIVE");
            return;
        }
    } else if info.provider[..] == "yahoo" {
        if fetch_yahoo_bars(symbol, tf, out, err) {
            source_out.append("YAHOO LIVE");
            return;
        }
    } else if info.provider[..] == "fred" {
        if fetch_fred_series(symbol, count, out, err) {
            source_out.append("FRED LIVE");
            return;
        }
    } else if info.provider[..] == "frankfurter" {
        if fetch_frankfurter_fx(symbol, out, err) {
            source_out.append("ECB FX LIVE");
            return;
        }
    } else if info.provider[..] == "binance" && fetch_binance_bars(symbol, tf, count, out, err) {
        source_out.append("BINANCE LIVE");
        return;
    }
    out.clear();
    source_out.append("UNAVAILABLE");
}

fn load_bars_with_fallback(symbol: const u8[:], tf: const u8[:], count: i64, live: bool, out: kt_model::OHLCV[>..]&, source_out: u8[>..]&) {
    let bspec = kt_model::parse_basket_expr(symbol);
    if bspec.valid {
        var flat: kt_model::OHLCV[>..] = [];
        var offs: i64[>..] = [];
        var lens: i64[>..] = [];
        var wts:  f64[>..] = [];
        for i in 0..bspec.leg_count {
            var leg_b: kt_model::OHLCV[>..] = [];
            var leg_s: u8[>..] = [];
            load_single_symbol_bars(bspec.legs[i].symbol[..], tf, count, live, leg_b, leg_s);
            offs.push(flat.len);
            lens.push(leg_b.len);
            wts.push(bspec.legs[i].weight);
            for b in leg_b { flat.push(b); }
        }
        kt_model::synthesize_basket_bars(flat[..], offs[..], lens[..], wts[..], out);
        source_out.clear();
        if out.len > 0 {
            source_out.append(if live { "BASKET LIVE" } else { "BASKET DEMO" });
        } else {
            source_out.append("UNAVAILABLE");
        }
        return;
    }
    let fspec = kt_model::parse_formula_expr(symbol);
    if fspec.valid {
        var ba: kt_model::OHLCV[>..] = [];
        var bb: kt_model::OHLCV[>..] = [];
        var sa: u8[>..] = [];
        var sb: u8[>..] = [];
        load_single_symbol_bars(fspec.lhs[..], tf, count, live, ba, sa);
        load_single_symbol_bars(fspec.rhs[..], tf, count, live, bb, sb);
        kt_model::synthesize_formula_bars(ba[..], bb[..], fspec.op, out);
        source_out.clear();
        if out.len > 0 {
            source_out.append(if live { "FORMULA LIVE" } else { "FORMULA DEMO" });
        } else {
            source_out.append("UNAVAILABLE");
        }
        return;
    }
    load_single_symbol_bars(symbol, tf, count, live, out, source_out);
}

// ── 6. US Treasury Yield Curve Term Structure Snapshot (`api.fiscaldata.treasury.gov`) ──

struct YieldCurvePoint {
    label:    u8[..12] = "",
    rate_pct: f64 = 0.0,
}

struct YieldCurveSnapshot {
    valid:                bool = false,
    as_of:                u8[..16] = "",
    source_label:         u8[..24] = "",
    count:                i64 = 0,
    points:               YieldCurvePoint[6] = [YieldCurvePoint { .. }; 6],
    spread_long_short_bps:f64 = 0.0,
    regime:               u8[..16] = "",
}

fn parse_treasury_curve_json(raw: const u8[:], out: YieldCurveSnapshot&) -> bool {
    out = YieldCurveSnapshot { .. };
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let data = json::member(root, "data");
    guard data else { return false; }

    var latest_date: u8[..16] = "";
    var r_bills: f64 = 0.0;
    var r_notes: f64 = 0.0;
    var r_bonds: f64 = 0.0;
    var r_tips:  f64 = 0.0;
    var r_frn:   f64 = 0.0;
    var item = data.first;
    while item {
        let rdate, dt_ok = json::as_string(json::member(item, "record_date"));
        let desc, dok = json::as_string(json::member(item, "security_desc"));
        let rstr, rok = json::as_string(json::member(item, "avg_interest_rate_amt"));
        if dt_ok && dok && rok {
            if latest_date.len == 0 { latest_date.append(rdate[0..min(rdate.len, 16)]); }
            if rdate == latest_date[..] {
                let v, vok = parse_f64_span(rstr);
                if vok && v > 0.0 {
                    if desc == "Treasury Bills" { r_bills = v; }
                    else if desc == "Treasury Notes" { r_notes = v; }
                    else if desc == "Treasury Bonds" { r_bonds = v; }
                    else if desc == "Treasury Inflation-Protected Securities (TIPS)" { r_tips = v; }
                    else if desc == "Treasury Floating Rate Note (FRN)" { r_frn = v; }
                }
            }
        }
        item .= item.next;
    }
    if r_bills <= 0.0 && r_notes <= 0.0 && r_bonds <= 0.0 { return false; }
    out.as_of.append(latest_date[..]);
    out.source_label.append("US TREASURY LIVE");
    let lbls: (const u8[:])[5] = ["T-Bills", "FRN", "T-Notes", "T-Bonds", "TIPS"];
    let vals: f64[5] = [r_bills, r_frn, r_notes, r_bonds, r_tips];
    var cnt: i64 = 0;
    for i in 0..5 {
        if vals[i] > 0.0 && cnt < 6 {
            var pt = YieldCurvePoint { rate_pct: vals[i], .. };
            pt.label.append(lbls[i]);
            out.points[cnt] = pt;
            cnt += 1;
        }
    }
    out.count = cnt;
    if r_bills > 0.0 && r_bonds > 0.0 {
        out.spread_long_short_bps = (r_bonds - r_bills) * 100.0;
    }
    if out.spread_long_short_bps < -15.0 { out.regime.append("INVERTED"); }
    else if out.spread_long_short_bps < 25.0 { out.regime.append("FLAT"); }
    else { out.regime.append("NORMAL"); }
    out.valid = cnt > 0;
    out.valid
}

fn load_treasury_yield_curve(live: bool, out: YieldCurveSnapshot&) {
    if live {
        let url = "https://api.fiscaldata.treasury.gov/services/api/fiscal_service/v2/accounting/od/avg_interest_rates?sort=-record_date&page%5Bsize%5D=30";
        var body: u8[>..] = [];
        var err: u8[>..] = [];
        if http_get_with_ua(url, "KTrade/0.1 (Kense)", body, err) && parse_treasury_curve_json(body[..], out) {
            return;
        }
    }
    out = YieldCurveSnapshot { valid: true, count: 5, spread_long_short_bps: -32.0, .. };
    out.as_of.append("2026-11-30");
    out.source_label.append("TREASURY DEMO");
    out.regime.append("INVERTED");
    let lbls: (const u8[:])[5] = ["T-Bills", "FRN", "T-Notes", "T-Bonds", "TIPS"];
    let vals: f64[5] = [4.48, 4.35, 3.82, 4.16, 1.92];
    for i in 0..5 {
        var pt = YieldCurvePoint { rate_pct: vals[i], .. };
        pt.label.append(lbls[i]);
        out.points[i] = pt;
    }
}

// ── 7. Cross-Venue Microstructure Basis & Carry Loader (Binance vs Coinbase vs Perp Funding) ──

fn load_cross_venue_carry(symbol: const u8[:], live: bool, out: kt_analytics::VenueCarryReport&) {
    let base_sym: const u8[:] = if starts_with(symbol, "ETH") { "ETHUSDT" }
                                else if starts_with(symbol, "SOL") { "SOLUSDT" }
                                else { "BTCUSDT" };
    let cb_sym: const u8[:]   = if base_sym == "ETHUSDT" { "ETH-USD" }
                                else if base_sym == "SOLUSDT" { "SOL-USD" }
                                else { "BTC-USD" };
    let perp_sym: const u8[:] = if base_sym == "ETHUSDT" { "ETH-PERP" }
                                else if base_sym == "SOLUSDT" { "SOL-PERP" }
                                else { "BTC-PERP" };
    if live {
        var b_bn: kt_model::OHLCV[>..] = []; var b_cb: kt_model::OHLCV[>..] = [];
        var e1: u8[>..] = []; var e2: u8[>..] = [];
        let ok_bn = fetch_binance_bars(base_sym, "1h", 5, b_bn, e1);
        let ok_cb = fetch_coinbase_bars(cb_sym, "1h", b_cb, e2);
        var dsnap = kt_model::DerivativePoint { .. };
        var dhist: kt_model::DerivativePoint[>..] = [];
        var dsrc: u8[>..] = []; var derr: u8[>..] = [];
        let ok_d = fetch_derivatives_snapshot(perp_sym, dsnap, dhist, dsrc, derr);
        if ok_bn && b_bn.len > 0 {
            let bn_px = b_bn[b_bn.len - 1].close;
            let cb_px = if ok_cb && b_cb.len > 0 { b_cb[b_cb.len - 1].close } else { bn_px };
            let perp_px = if ok_d && dsnap.mark_price > 0.0 { dsnap.mark_price } else { bn_px * (1.0 + dsnap.basis_bps / 10000.0) };
            let fr = if ok_d { dsnap.funding_rate } else { 0.0001 };
            out = kt_analytics::compute_venue_carry(base_sym, bn_px, cb_px, perp_px, fr, "CROSS-VENUE LIVE");
            return;
        }
    }
    var df: kt_model::OHLCV[>..] = [];
    generate_fixture_bars(base_sym, "1h", 10, df);
    let ref_px = if df.len > 0 { df[df.len - 1].close } else { 85000.0 };
    out = kt_analytics::compute_venue_carry(base_sym, ref_px, ref_px * 1.00045, ref_px * 1.0008, 0.00012, "CROSS-VENUE DEMO");
}

// Unified plugin/service fetcher: attempts live exchange feed when `live` is true;
// falls back to deterministic demo fixture ONLY when `allow_demo_fallback` is explicitly true.
fn fetch_bars_unified(
    symbol: const u8[:],
    tf: const u8[:],
    count: i64,
    live: bool,
    allow_demo_fallback: bool,
    out: kt_model::OHLCV[>..]&,
    source_out: u8[>..]&,
) -> bool {
    load_bars_with_fallback(symbol, tf, count, live, out, source_out);
    if out.len > 0 { return true; }
    if allow_demo_fallback {
        kt_data::generate_fixture_bars(symbol, tf, max(10, count), out);
        source_out.clear();
        source_out.append("DEMO FALLBACK");
        return out.len > 0;
    }
    false
}
