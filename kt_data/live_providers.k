// KTrade Data — Real Pure-K HTTPS Live Market Data Providers
// Supports Binance (Spot + Futures `.P` + US fallback), Coinbase Exchange, and Hyperliquid Perps.
// Uses K stdlib `http.client` (native TLS 1.2/1.3).

namespace kt_data;

import std;
import json;
import math;
import time;
import http.client;
import ktrade_core;

// Parse ASCII decimal/scientific float from bytes[pos..end]
fn parse_f64_span(s: const u8[:]) -> f64, bool {
    var i: i64 = 0;
    while i < s.len && (s[i] == ' ' || s[i] == '"' || s[i] == '\t') { i += 1; }
    if i >= s.len { return 0.0, false; }
    var neg = false;
    if s[i] == '-' { neg = true; i += 1; }
    else if s[i] == '+' { i += 1; }
    var val: f64 = 0.0;
    var has_dig = false;
    while i < s.len && s[i] >= '0' && s[i] <= '9' {
        val = val * 10.0 + ((s[i] - '0'));
        has_dig = true;
        i += 1;
    }
    if i < s.len && s[i] == '.' {
        i += 1;
        var frac: f64 = 0.1;
        while i < s.len && s[i] >= '0' && s[i] <= '9' {
            val += ((s[i] - '0')) * frac;
            frac *= 0.1;
            has_dig = true;
            i += 1;
        }
    }
    if i < s.len && (s[i] == 'e' || s[i] == 'E') {
        i += 1;
        var eneg = false;
        if i < s.len && s[i] == '-' { eneg = true; i += 1; }
        else if i < s.len && s[i] == '+' { i += 1; }
        if i >= s.len || !ascii::is_digit(s[i]) { return 0.0, false; }
        var exp_v: i64 = 0;
        while i < s.len && s[i] >= '0' && s[i] <= '9' {
            exp_v = exp_v * 10 + ((s[i] - '0'));
            if exp_v > 308 { return 0.0, false; }
            i += 1;
        }
        if eneg { exp_v = -exp_v; }
        val *= pow(10.0, exp_v as f64);
    }
    if !has_dig || i != s.len || !(val < 1e300) { return 0.0, false; }
    return if neg { -val } else { val }, true;
}

fn parse_i64_span(s: const u8[:]) -> i64, bool {
    var i: i64 = 0;
    while i < s.len && (s[i] == ' ' || s[i] == '"') { i += 1; }
    if i >= s.len { return 0, false; }
    var neg = false;
    if s[i] == '-' { neg = true; i += 1; }
    var v: i64 = 0;
    var has_dig = false;
    while i < s.len && s[i] >= '0' && s[i] <= '9' {
        let digit: i64 = s[i] - '0';
        if v > (9223372036854775807 - digit) / 10 { return 0, false; }
        v = v * 10 + digit;
        has_dig = true;
        i += 1;
    }
    if !has_dig || i != s.len { return 0, false; }
    return if neg { -v } else { v }, true;
}

fn valid_instrument(symbol: const u8[:]) -> bool {
    if symbol.len == 0 || symbol.len > 32 || (!ascii::is_alnum(symbol[0]) && symbol[0] != '^') { return false; }
    for b in symbol {
        if !ascii::is_alnum(b) && b != '-' && b != '_' && b != '.' && b != '^' && b != '=' { return false; }
    }
    true
}

fn valid_candle(b: kt_model::OHLCV) -> bool {
    b.time > 0 && b.low > 0.0 && b.high < 1e300 &&
    b.open >= b.low && b.open <= b.high && b.close >= b.low && b.close <= b.high &&
    b.volume >= 0.0 && b.volume < 1e300
}

fn http_fetch(method: const u8[:], url: const u8[:], body: const u8[:], out: u8[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    var req = http::Request { .. };
    req.method.clear();
    req.method.append(method);
    req.url.clear();
    req.url.append(url);
    req.connect_timeout_ms = 5000;
    req.timeout_ms = 12000;
    req.max_response_bytes = 8388608;
    req.headers.append("User-Agent: KTrade/0.1 (KGPUI)\r\n");
    if body.len > 0 {
        req.headers.append("Content-Type: application/json\r\n");
        req.body.append(body);
    }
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

// Parse Binance kline JSON array-of-arrays: [[openTime, "O", "H", "L", "C", "V", ...], ...]
fn parse_binance_klines(raw: const u8[:], out: kt_model::OHLCV[>..]&) -> bool {
    out.clear();
    var i: i64 = 0;
    let n = raw.len;
    // Skip outer '['
    while i < n && raw[i] != '[' { i += 1; }
    if i >= n { return false; }
    i += 1;

    while i < n {
        while i < n && raw[i] != '[' && raw[i] != ']' { i += 1; }
        if i >= n || raw[i] == ']' { break; }
        i += 1; // enter inner bar array
        var fields_t: i64 = 0;
        var vals: f64[5] = [0.0; 5]; // O, H, L, C, V
        var trade_cnt: i64 = 0;
        var taker_buy: f64 = 0.0;
        var fidx: i64 = 0;
        var ok_row = true;

        while i < n && raw[i] != ']' {
            while i < n && (raw[i] == ' ' || raw[i] == ',' || raw[i] == '\n' || raw[i] == '\r') { i += 1; }
            if i >= n || raw[i] == ']' { break; }
            var tok_start = i;
            if raw[i] == '"' {
                i += 1;
                tok_start = i;
                while i < n && raw[i] != '"' { i += 1; }
                let tok_end = i;
                if i < n { i += 1; }
                if fidx >= 1 && fidx <= 5 {
                    let fv, fok = parse_f64_span(raw[tok_start..tok_end]);
                    if fok { vals[fidx - 1] = fv; } else { ok_row = false; }
                } else if fidx == 9 {
                    let fv, fok = parse_f64_span(raw[tok_start..tok_end]);
                    if fok && fv >= 0.0 { taker_buy = fv; }
                }
            } else {
                while i < n && raw[i] != ',' && raw[i] != ']' && raw[i] != ' ' { i += 1; }
                let tok_end = i;
                if fidx == 0 {
                    let iv, iok = parse_i64_span(raw[tok_start..tok_end]);
                    if iok { fields_t = iv; } else { ok_row = false; }
                } else if fidx >= 1 && fidx <= 5 {
                    let fv, fok = parse_f64_span(raw[tok_start..tok_end]);
                    if fok { vals[fidx - 1] = fv; } else { ok_row = false; }
                } else if fidx == 8 {
                    let iv, iok = parse_i64_span(raw[tok_start..tok_end]);
                    if iok && iv >= 0 { trade_cnt = iv; }
                } else if fidx == 9 {
                    let fv, fok = parse_f64_span(raw[tok_start..tok_end]);
                    if fok && fv >= 0.0 { taker_buy = fv; }
                }
            }
            fidx += 1;
        }
        if i < n && raw[i] == ']' { i += 1; }
        if ok_row && fidx >= 6 && fields_t > 0 {
            let clamped_buy = if taker_buy > vals[4] { vals[4] } else { taker_buy };
            let candle = kt_model::OHLCV {
                time:          fields_t,
                open:          vals[0],
                high:          vals[1],
                low:           vals[2],
                close:         vals[3],
                volume:        vals[4],
                taker_buy_vol: clamped_buy,
                trade_count:   trade_cnt,
            };
            if valid_candle(candle) && (out.len == 0 || candle.time > out[out.len - 1].time) {
                out.push(candle);
            }
        }
    }
    out.len > 0
}

// Use the same public market-data origin for the initial spot window,
// historical pages and streamed updates. Keep futures on their own venue.
fn fetch_binance_window(symbol: const u8[:], tf: const u8[:], end_ms: i64, limit: i64, out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    let futures = ends_with(symbol, ".P");
    let interval = kt_model::binance_interval(tf, futures);
    if interval.len == 0 {
        err.append("unsupported Binance timeframe");
        return false;
    }
    let ticker = if futures { symbol[..symbol.len - 2] } else { symbol };
    var url: u8[>..] = [];
    if futures { url.append("https://fapi.binance.com/fapi/v1/klines?symbol="); }
    else { url.append("https://data-api.binance.vision/api/v3/klines?symbol="); }
    url.append(ticker);
    url.append("&interval=");
    url.append(interval);
    if end_ms > 0 {
        url.append("&endTime=");
        format(url, end_ms - 1);
    }
    url.append("&limit=");
    format(url, limit);
    var body: u8[>..] = [];
    if !http_fetch("GET", url[..], "", body, err) { return false; }
    if !parse_binance_klines(body[..], out) {
        err.append("no valid Binance candles");
        return false;
    }
    true
}

fn fetch_binance_bars(symbol: const u8[:], tf: const u8[:], limit: i64, out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    fetch_binance_window(symbol, tf, 0, clamp(limit, 10, 1000), out, err)
}

fn fetch_binance_bars_before(symbol: const u8[:], tf: const u8[:], end_time_ms: i64, limit: i64, out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    if end_time_ms <= 0 { return false; }
    fetch_binance_window(symbol, tf, end_time_ms, clamp(limit, 10, 500), out, err)
}

// Parse Coinbase candles JSON: [[time_sec, low, high, open, close, volume], ...] (descending!)
fn parse_coinbase_candles(raw: const u8[:], out: kt_model::OHLCV[>..]&) -> bool {
    var tmp: kt_model::OHLCV[>..] = [];
    var i: i64 = 0;
    let n = raw.len;
    while i < n && raw[i] != '[' { i += 1; }
    if i >= n { return false; }
    i += 1;
    while i < n {
        while i < n && raw[i] != '[' && raw[i] != ']' { i += 1; }
        if i >= n || raw[i] == ']' { break; }
        i += 1;
        var t_sec: i64 = 0;
        var ok_row = true;
        var nums: f64[5] = [0.0; 5]; // low, high, open, close, vol
        var fidx: i64 = 0;
        while i < n && raw[i] != ']' {
            while i < n && (raw[i] == ' ' || raw[i] == ',' || raw[i] == '\n') { i += 1; }
            if i >= n || raw[i] == ']' { break; }
            let st = i;
            while i < n && raw[i] != ',' && raw[i] != ']' && raw[i] != ' ' { i += 1; }
            if fidx == 0 {
                let iv, _ = parse_i64_span(raw[st..i]);
                t_sec = iv;
            } else if fidx >= 1 && fidx <= 5 {
                let fv, valid = parse_f64_span(raw[st..i]);
                if !valid { ok_row = false; }
                nums[fidx - 1] = fv;
            }
            fidx += 1;
        }
        if i < n && raw[i] == ']' { i += 1; }
        if ok_row && fidx >= 6 && t_sec > 0 && t_sec <= 9223372036854775 {
            let candle = kt_model::OHLCV {
                time:   t_sec * 1000,
                open:   nums[2],
                high:   nums[1],
                low:    nums[0],
                close:  nums[3],
                volume: nums[4],
            };
            if valid_candle(candle) { tmp.push(candle); }
        }
    }
    // Reverse to ascending order via BarStore sort/dedupe
    var store = BarStore { .. };
    bar_store_set(store, tmp[..]);
    out.clear();
    for b in store.bars { out.push(b); }
    out.len > 0
}

fn fetch_coinbase_bars(symbol: const u8[:], tf: const u8[:], out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    let gran = kt_model::timeframe_ms(tf) / 1000;
    if kt_model::candle_interval(tf).len == 0 ||
       (gran != 60 && gran != 300 && gran != 900 && gran != 3600 && gran != 21600 && gran != 86400) {
        err.append("unsupported Coinbase timeframe");
        return false;
    }
    var pair: u8[>..] = [];
    if ends_with(symbol, "USDT") {
        pair.append(symbol[0..(symbol.len - 4)]);
        pair.append("-USD");
    } else if ends_with(symbol, ".P") {
        let base = symbol[0..(symbol.len - 2)];
        if ends_with(base, "USDT") {
            pair.append(base[0..(base.len - 4)]);
            pair.append("-USD");
        } else {
            pair.append(base);
        }
    } else {
        pair.append(symbol);
    }

    var url: u8[>..] = [];
    url.append("https://api.exchange.coinbase.com/products/");
    url.append(pair[..]);
    url.append("/candles?granularity=");
    format(url, gran);

    var body: u8[>..] = [];
    if !http_fetch("GET", url[..], "", body, err) { return false; }
    parse_coinbase_candles(body[..], out)
}

// Extract field value inside a flat JSON object slice `{"t":1700...,"o":"1.2",...}`
fn extract_json_field(obj: const u8[:], key: const u8[:], val_out: u8[>..]&) -> bool {
    val_out.clear();
    var needle: u8[..16] = "";
    needle.push('"');
    needle.append(key);
    needle.append("\":");
    let n = obj.len;
    let m = needle.len;
    if m == 0 || n < m { return false; }
    for i in 0..(n - m + 1) {
        var matched = true;
        for j in 0..m {
            if obj[i + j] != needle[j] { matched = false; break; }
        }
        if matched {
            var p = i + m;
            while p < n && obj[p] == ' ' { p += 1; }
            if p >= n { return false; }
            if obj[p] == '"' {
                p += 1;
                let st = p;
                while p < n && obj[p] != '"' { p += 1; }
                val_out.append(obj[st..p]);
                return true;
            }
            let st = p;
            while p < n && obj[p] != ',' && obj[p] != '}' && obj[p] != ' ' { p += 1; }
            val_out.append(obj[st..p]);
            return true;
        }
    }
    false
}

fn parse_hyperliquid_candles(raw: const u8[:], out: kt_model::OHLCV[>..]&) -> bool {
    out.clear();
    var i: i64 = 0;
    let n = raw.len;
    var fld: u8[>..] = [];
    while i < n {
        while i < n && raw[i] != '{' { i += 1; }
        if i >= n { break; }
        let st = i;
        while i < n && raw[i] != '}' { i += 1; }
        if i >= n { break; }
        let obj = raw[st..(i + 1)];
        i += 1;
        var b = kt_model::OHLCV { .. };
        if !extract_json_field(obj, "t", fld) { continue; }
        let tv, tok = parse_i64_span(fld[..]);
        if !tok { continue; }
        b.time = tv;
        var values: f64[5] = [0.0; 5];
        let keys: (const u8[:])[5] = ["o", "h", "l", "c", "v"];
        var valid = true;
        for j in 0..5 {
            if !extract_json_field(obj, keys[j], fld) { valid = false; break; }
            let v, ok = parse_f64_span(fld[..]);
            if !ok { valid = false; break; }
            values[j] = v;
        }
        if !valid { continue; }
        b.open = values[0]; b.high = values[1]; b.low = values[2]; b.close = values[3]; b.volume = values[4];
        if valid_candle(b) && (out.len == 0 || b.time > out[out.len - 1].time) {
            out.push(b);
        }
    }
    out.len > 0
}

fn fetch_hyperliquid_bars(symbol: const u8[:], tf: const u8[:], count: i64, out: kt_model::OHLCV[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    let interval = kt_model::candle_interval(tf);
    if interval.len == 0 || interval == "1s" || interval == "6h" {
        err.append("unsupported Hyperliquid timeframe");
        return false;
    }
    let step_ms = kt_model::timeframe_ms(tf);
    let now_ms = time::wall_ns() / 1000000;
    let start_ms = now_ms - clamp(count, 20, 500) * step_ms;

    var coin: u8[>..] = [];
    if ends_with(symbol, "-PERP") {
        coin.append(symbol[0..(symbol.len - 5)]);
    } else if ends_with(symbol, "USDT.P") {
        coin.append(symbol[0..(symbol.len - 6)]);
    } else if ends_with(symbol, "USDT") {
        coin.append(symbol[0..(symbol.len - 4)]);
    } else {
        coin.append(symbol);
    }

    var req_body: u8[>..] = [];
    req_body.append("{\"type\":\"candleSnapshot\",\"req\":{\"coin\":\"");
    req_body.append(coin[..]);
    req_body.append("\",\"interval\":\"");
    req_body.append(interval);
    req_body.append("\",\"startTime\":");
    format(req_body, start_ms);
    req_body.append(",\"endTime\":");
    format(req_body, now_ms);
    req_body.append("}}");

    var resp_body: u8[>..] = [];
    if !http_fetch("POST", "https://api.hyperliquid.xyz/info", req_body[..], resp_body, err) {
        return false;
    }
    parse_hyperliquid_candles(resp_body[..], out)
}

// ── Real L2 Order Book & AggTrade Public Fetchers (Binance Spot/Futures + Hyperliquid) ──

fn parse_binance_level_array(arr: json::Node?, out: kt_orderflow::OrderBookLevel[>..]&) {
    out.clear();
    guard arr else { return; }
    var row = arr.first;
    while row && out.len < 64 {
        let p_node = row.first;
        if p_node {
            let q_node = p_node.next;
            if q_node {
                let ps, pok = json::as_string(p_node);
                let qs, qok = json::as_string(q_node);
                if pok && qok {
                    let px, pxok = parse_f64_span(ps);
                    let qv, qvok = parse_f64_span(qs);
                    if pxok && qvok && px > 0.0 && qv >= 0.0 {
                        out.push(kt_orderflow::OrderBookLevel { price: px, qty: qv, orders: 1 });
                    }
                }
            }
        }
        row .= row.next;
    }
}

fn parse_binance_depth_json(raw: const u8[:], symbol: const u8[:], ob_out: kt_orderflow::OrderBookL2&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let uid, uok = json::as_i64(json::member(root, "lastUpdateId"));
    if !uok || uid < 0 { return false; }
    var bids: kt_orderflow::OrderBookLevel[>..] = [];
    var asks: kt_orderflow::OrderBookLevel[>..] = [];
    parse_binance_level_array(json::member(root, "bids"), bids);
    parse_binance_level_array(json::member(root, "asks"), asks);
    let ts_ms = time::wall_ns() / 1000000;
    kt_orderflow::ob_apply_snapshot(ob_out, symbol, uid, ts_ms, bids[..], asks[..])
}

fn fetch_binance_depth(symbol: const u8[:], limit: i64, ob_out: kt_orderflow::OrderBookL2&, err: u8[>..]&) -> bool {
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    let futures = ends_with(symbol, ".P");
    let ticker = if futures { symbol[..symbol.len - 2] } else { symbol };
    var url: u8[>..] = [];
    if futures { url.append("https://fapi.binance.com/fapi/v1/depth?symbol="); }
    else { url.append("https://data-api.binance.vision/api/v3/depth?symbol="); }
    url.append(ticker);
    url.append("&limit=");
    let lim = if limit <= 20 { 20 } else { 50 };
    format(url, lim);
    var body: u8[>..] = [];
    if !http_fetch("GET", url[..], "", body, err) { return false; }
    parse_binance_depth_json(body[..], symbol, ob_out)
}

fn parse_binance_agg_trades_json(raw: const u8[:], out: kt_model::AggTrade[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    var item = root.first;
    while item {
        let aid, aok = json::as_i64(json::member(item, "a"));
        let ps, pok = json::as_string(json::member(item, "p"));
        let qs, qok = json::as_string(json::member(item, "q"));
        let ts, tok = json::as_i64(json::member(item, "T"));
        let is_bm, mok = json::as_bool(json::member(item, "m"));
        if aok && pok && qok && tok && mok {
            let px, pxok = parse_f64_span(ps);
            let qv, qvok = parse_f64_span(qs);
            if pxok && qvok && px > 0.0 && qv > 0.0 && ts > 0 {
                out.push(kt_model::AggTrade {
                    time_ms:        ts,
                    price:          px,
                    qty:            qv,
                    is_buyer_maker: is_bm,
                    trade_id:       aid,
                });
            }
        }
        item .= item.next;
    }
    out.len > 0
}

fn fetch_binance_agg_trades(symbol: const u8[:], limit: i64, out: kt_model::AggTrade[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    let futures = ends_with(symbol, ".P");
    let ticker = if futures { symbol[..symbol.len - 2] } else { symbol };
    var url: u8[>..] = [];
    if futures { url.append("https://fapi.binance.com/fapi/v1/aggTrades?symbol="); }
    else { url.append("https://data-api.binance.vision/api/v3/aggTrades?symbol="); }
    url.append(ticker);
    url.append("&limit=");
    format(url, clamp(limit, 10, 500));
    var body: u8[>..] = [];
    if !http_fetch("GET", url[..], "", body, err) { return false; }
    parse_binance_agg_trades_json(body[..], out)
}

fn parse_hyperliquid_l2_json(raw: const u8[:], symbol: const u8[:], ob_out: kt_orderflow::OrderBookL2&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let ts, tok = json::as_i64(json::member(root, "time"));
    let levels = json::member(root, "levels");
    guard levels else { return false; }
    let bid_arr = levels.first;
    guard bid_arr else { return false; }
    let ask_arr = bid_arr.next;
    guard ask_arr else { return false; }

    var bids: kt_orderflow::OrderBookLevel[>..] = [];
    var asks: kt_orderflow::OrderBookLevel[>..] = [];
    var nb = bid_arr.first;
    while nb && bids.len < 64 {
        let ps, pok = json::as_string(json::member(nb, "px"));
        let ss, sok = json::as_string(json::member(nb, "sz"));
        let oc, ook = json::as_i64(json::member(nb, "n"));
        if pok && sok {
            let px, pxok = parse_f64_span(ps);
            let sz, szok = parse_f64_span(ss);
            if pxok && szok && px > 0.0 && sz > 0.0 {
                bids.push(kt_orderflow::OrderBookLevel { price: px, qty: sz, orders: if ook && oc > 0 { oc as i32 } else { 1 } });
            }
        }
        nb .= nb.next;
    }
    var na = ask_arr.first;
    while na && asks.len < 64 {
        let ps, pok = json::as_string(json::member(na, "px"));
        let ss, sok = json::as_string(json::member(na, "sz"));
        let oc, ook = json::as_i64(json::member(na, "n"));
        if pok && sok {
            let px, pxok = parse_f64_span(ps);
            let sz, szok = parse_f64_span(ss);
            if pxok && szok && px > 0.0 && sz > 0.0 {
                asks.push(kt_orderflow::OrderBookLevel { price: px, qty: sz, orders: if ook && oc > 0 { oc as i32 } else { 1 } });
            }
        }
        na .= na.next;
    }
    let ts_use = if tok && ts > 0 { ts } else { time::wall_ns() / 1000000 };
    kt_orderflow::ob_apply_snapshot(ob_out, symbol, ts_use, ts_use, bids[..], asks[..])
}

fn fetch_hyperliquid_l2(symbol: const u8[:], ob_out: kt_orderflow::OrderBookL2&, err: u8[>..]&) -> bool {
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    var coin: u8[>..] = [];
    if ends_with(symbol, "-PERP") { coin.append(symbol[0..(symbol.len - 5)]); }
    else if ends_with(symbol, "USDT.P") { coin.append(symbol[0..(symbol.len - 6)]); }
    else if ends_with(symbol, "USDT") { coin.append(symbol[0..(symbol.len - 4)]); }
    else { coin.append(symbol); }

    var req: u8[>..] = [];
    req.append("{\"type\":\"l2Book\",\"coin\":\"");
    req.append(coin[..]);
    req.append("\"}");
    var body: u8[>..] = [];
    if !http_fetch("POST", "https://api.hyperliquid.xyz/info", req[..], body, err) { return false; }
    parse_hyperliquid_l2_json(body[..], symbol, ob_out)
}

fn parse_hyperliquid_trades_json(raw: const u8[:], out: kt_model::AggTrade[>..]&) -> bool {
    out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    var item = root.first;
    while item {
        let side, sok = json::as_string(json::member(item, "side"));
        let ps, pok = json::as_string(json::member(item, "px"));
        let ss, qok = json::as_string(json::member(item, "sz"));
        let ts, tok = json::as_i64(json::member(item, "time"));
        let tid, iok = json::as_i64(json::member(item, "tid"));
        if sok && pok && qok && tok {
            let px, pxok = parse_f64_span(ps);
            let sz, szok = parse_f64_span(ss);
            if pxok && szok && px > 0.0 && sz > 0.0 && ts > 0 {
                // Hyperliquid side "B" = aggressive buy (buyer is taker => is_buyer_maker=false); "A" = aggressive sell
                let is_bm = side != "B";
                out.push(kt_model::AggTrade {
                    time_ms:        ts,
                    price:          px,
                    qty:            sz,
                    is_buyer_maker: is_bm,
                    trade_id:       if iok { tid } else { 0 },
                });
            }
        }
        item .= item.next;
    }
    out.len > 0
}

fn fetch_hyperliquid_trades(symbol: const u8[:], out: kt_model::AggTrade[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    err.clear();
    if !valid_instrument(symbol) { err.append("invalid symbol"); return false; }
    var coin: u8[>..] = [];
    if ends_with(symbol, "-PERP") { coin.append(symbol[0..(symbol.len - 5)]); }
    else if ends_with(symbol, "USDT.P") { coin.append(symbol[0..(symbol.len - 6)]); }
    else if ends_with(symbol, "USDT") { coin.append(symbol[0..(symbol.len - 4)]); }
    else { coin.append(symbol); }

    var req: u8[>..] = [];
    req.append("{\"type\":\"recentTrades\",\"coin\":\"");
    req.append(coin[..]);
    req.append("\"}");
    var body: u8[>..] = [];
    if !http_fetch("POST", "https://api.hyperliquid.xyz/info", req[..], body, err) { return false; }
    parse_hyperliquid_trades_json(body[..], out)
}

fn fetch_live_orderbook(symbol: const u8[:], ob_out: kt_orderflow::OrderBookL2&, source_out: u8[>..]&, err: u8[>..]&) -> bool {
    source_out.clear();
    err.clear();
    let info = find_symbol_info(symbol);
    if info.provider[..] == "hyperliquid" || ends_with(symbol, "-PERP") {
        if fetch_hyperliquid_l2(symbol, ob_out, err) {
            source_out.append("HYPERLIQUID L2");
            return true;
        }
    } else if info.provider[..] == "binance" {
        if fetch_binance_depth(symbol, 50, ob_out, err) {
            source_out.append("BINANCE L2");
            return true;
        }
        // Fallback to Hyperliquid L2 for perps if Binance Futures is geo-restricted
        if ends_with(symbol, ".P") && fetch_hyperliquid_l2(symbol, ob_out, err) {
            source_out.append("HYPERLIQUID L2");
            return true;
        }
    }
    source_out.append("UNAVAILABLE");
    false
}

fn fetch_live_trades(symbol: const u8[:], out: kt_model::AggTrade[>..]&, source_out: u8[>..]&, err: u8[>..]&) -> bool {
    out.clear();
    source_out.clear();
    err.clear();
    let info = find_symbol_info(symbol);
    if info.provider[..] == "hyperliquid" || ends_with(symbol, "-PERP") {
        if fetch_hyperliquid_trades(symbol, out, err) {
            source_out.append("HYPERLIQUID TAPE");
            return true;
        }
    } else if info.provider[..] == "binance" {
        if fetch_binance_agg_trades(symbol, 200, out, err) {
            source_out.append("BINANCE TAPE");
            return true;
        }
        if ends_with(symbol, ".P") && fetch_hyperliquid_trades(symbol, out, err) {
            source_out.append("HYPERLIQUID TAPE");
            return true;
        }
    }
    source_out.append("UNAVAILABLE");
    false
}
