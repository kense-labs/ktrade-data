// KTrade Data — Pure-K RFC 6455 + TLS 1.3 Real-Time WebSocket Kline Stream
// Uses K stdlib `net`, `tls`, and `net.ws` (zero external C/Rust/Node deps).
// Supports non-blocking polling, Ping/Pong keep-alive, and Binance Spot/Futures kline frames.

namespace kt_data;

import std;
import json;
import math;
import net;
import os;
import base64;
import tls;
import net.ws;
import ktrade_core;
import .live_providers;

const MAX_WS_FRAME_BYTES: i64 = 262144;
const MAX_WS_BUFFER_BYTES: i64 = MAX_WS_FRAME_BYTES + 14;

root struct WsKlineStream {
    sock:        i64 = -1,
    tls_conn:    tls::Conn = tls::Conn { .. },
    connected:   bool = false,
    recv_buf:    u8[>..] = [],
    symbol:      u8[..32] = "",
    timeframe:   u8[..16] = "1h",
    want_write:  bool = false,
    rx_frames:   i64 = 0,
    last_bar_ms: i64 = 0,
}

fn ws_stream_close(st: WsKlineStream&) {
    if st.connected && tls::conn_valid(st.tls_conn) {
        var cframe: u8[>..] = [];
        var mask: u8[4] = [0; 4];
        if random_bytes(mask[..]) {
            ws::encode_close(1000, "bye", true, mask, cframe);
            let _ = tls::write_some(st.tls_conn, cframe[..]);
        }
        tls::conn_close(st.tls_conn, false);
    }
    if st.sock >= 0 {
        net::close(st.sock);
    }
    st.sock = -1;
    st.tls_conn = tls::Conn { .. };
    st.connected = false;
    st.want_write = false;
    st.last_bar_ms = 0;
    st.rx_frames = 0;
    st.symbol.clear();
    st.timeframe.clear();
    st.recv_buf.clear();
}

fn ws_lower(b: u8) -> u8 {
    if b >= 'A' && b <= 'Z' { b + 32 } else { b }
}

fn append_lower_ascii(out: u8[>..]&, s: const u8[:]) {
    for ch in s { out.push(ws_lower(ch)); }
}

fn ws_field_eq(value: const u8[:], expected: const u8[:]) -> bool {
    if value.len != expected.len { return false; }
    for i in 0..value.len {
        if ws_lower(value[i]) != ws_lower(expected[i]) { return false; }
    }
    true
}

fn ws_valid_upgrade(header: const u8[:], expected_accept: const u8[:]) -> bool {
    let status, rows, ok = split_once(header, "\r\n");
    if !ok || !starts_with(status, "HTTP/1.1 101 ") { return false; }
    var protocol = false;
    var upgrade = false;
    var accepted = false;
    for row in split(rows, "\r\n") {
        if row.len == 0 { break; }
        let key, value, has_value = split_once(row, ':');
        if !has_value { return false; }
        if ws_field_eq(key, "upgrade") {
            if protocol || !ws_field_eq(trim(value), "websocket") { return false; }
            protocol = true;
        } else if ws_field_eq(key, "connection") {
            for word in split(value, ',') {
                if ws_field_eq(trim(word), "upgrade") { upgrade = true; }
            }
        } else if ws_field_eq(key, "sec-websocket-accept") {
            if accepted || trim(value) != expected_accept { return false; }
            accepted = true;
        } else if ws_field_eq(key, "sec-websocket-extensions") || ws_field_eq(key, "sec-websocket-protocol") {
            // No extensions or subprotocols were offered.
            return false;
        }
    }
    protocol && upgrade && accepted
}

fn find_header_end(buf: const u8[:]) -> i64 {
    if buf.len < 4 { return -1; }
    for i in 0..(buf.len - 3) {
        if buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n' {
            return i + 4;
        }
    }
    -1
}

// Nonblocking TLS may need to read or write additional records before
// returning application bytes. Bound retries by a single operation deadline.
fn ws_wait_tls(tc: tls::Conn, code: i64, deadline: i64) -> bool {
    if code != -2 && code != -3 { return false; }
    let remaining = deadline - clock_ns();
    if remaining <= 0 { return false; }
    let events: i32 = if code == -3 { 2 } else { 1 };
    let timeout = ((remaining + 999999) / 1000000) as i32;
    net::poll_multi(tc.sock, events, 0, 0, timeout) > 0
}

fn tls_write_all_ws(tc: tls::Conn, data: const u8[:]) -> bool {
    let deadline = clock_ns() + 4000000000;
    var off: i64 = 0;
    while off < data.len {
        let n = tls::write_some(tc, data[off..data.len]);
        if n <= 0 {
            if ws_wait_tls(tc, n, deadline) { continue; }
            return false;
        }
        off += n;
    }
    true
}

// Connect a real RFC 6455 WebSocket stream over TLS 1.3 to Binance Spot/Futures kline endpoint
fn ws_stream_connect(st: WsKlineStream&, symbol: const u8[:], tf: const u8[:]) -> bool {
    ws_stream_close(st);
    let is_futures = ends_with(symbol, ".P");
    let raw_sym: const u8[:] = if is_futures { symbol[0..(symbol.len - 2)] } else { symbol };
    if raw_sym.len == 0 || symbol.len > 32 || tf.len == 0 || tf.len > 16 { return false; }
    for ch in raw_sym {
        if !ascii::is_alnum(ch) && ch != '_' { return false; }
    }
    var nonce: u8[16] = [0; 16];
    if !random_bytes(nonce[..]) { return false; }
    let host: const u8[:] = if is_futures { "fstream.binance.com" } else { "data-stream.binance.vision" };
    let port: i32 = 443;
    let interval = kt_model::binance_interval(tf, is_futures);
    if interval.len == 0 { return false; }

    let sock = net::connect_tcp(host, port, 4000);
    if sock < 0 { return false; }
    let _ = net::set_timeout(sock, 4000, 4000);
    let _ = net::set_nodelay(sock, true);

    let tc = tls::client_open(sock, host, "", "", "", true);
    if !tls::conn_valid(tc) {
        net::close(sock);
        return false;
    }
    if tls::handshake(tc, 4000) != 1 {
        tls::conn_close(tc, true);
        net::close(sock);
        return false;
    }

    // Build RFC 6455 opening HTTP/1.1 Upgrade request
    var ws_key: u8[>..] = [];
    base64::encode(ws_key, nonce[..]);
    var req: u8[>..] = [];
    req.append("GET /ws/");
    append_lower_ascii(req, raw_sym);
    req.append("@kline_");
    req.append(interval);
    req.append(" HTTP/1.1\r\nHost: ");
    req.append(host);
    req.append("\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ");
    req.append(ws_key);
    req.append("\r\nSec-WebSocket-Version: 13\r\nUser-Agent: KTrade/0.1\r\n\r\n");

    if !tls_write_all_ws(tc, req[..]) {
        tls::conn_close(tc, true);
        net::close(sock);
        return false;
    }

    var hdr_buf: u8[>..] = [];
    var hdr_end: i64 = -1;
    let deadline = clock_ns() + 4000000000;
    while hdr_buf.len < 8192 && clock_ns() < deadline {
        let rn = tls::read_some(tc, hdr_buf, min(4096, 8192 - hdr_buf.len));
        if rn <= 0 {
            if ws_wait_tls(tc, rn, deadline) { continue; }
            break;
        }
        hdr_end = find_header_end(hdr_buf[..]);
        if hdr_end >= 0 { break; }
    }

    var expected_accept: u8[>..] = [];
    ws::accept_key(ws_key, expected_accept);
    if hdr_end < 0 || !ws_valid_upgrade(hdr_buf[0..hdr_end], expected_accept[..]) {
        tls::conn_close(tc, true);
        net::close(sock);
        return false;
    }

    st.sock = sock;
    st.tls_conn = tc;
    st.connected = true;
    st.symbol.clear(); st.symbol.append(symbol[0..min(symbol.len, 32)]);
    st.timeframe.clear(); st.timeframe.append(tf[0..min(tf.len, 16)]);
    st.recv_buf.clear();
    if hdr_end < hdr_buf.len {
        st.recv_buf.append(hdr_buf[hdr_end..hdr_buf.len]);
    }
    true
}

fn read_ws_decimal(node: json::Node?, key: const u8[:]) -> f64, bool {
    let value, ok = json::as_string(json::member(node, key));
    if !ok { return 0.0, false; }
    parse_f64_span(value)
}

// Read the candle only from the nested kline object. A live subscription
// also requires matching envelope and candle symbols and the exact interval.
fn parse_binance_ws_kline(payload: const u8[:], bar_out: kt_model::OHLCV&, is_closed_out: bool&,
                           symbol: const u8[:] = "", interval: const u8[:] = "") -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(payload, nodes, decoded);
    guard root else { return false; }
    let event, event_ok = json::as_string(json::member(root, "e"));
    if !event_ok || event != "kline" { return false; }
    let kline = json::member(root, "k");
    guard kline else { return false; }
    if symbol.len > 0 {
        let ticker = if ends_with(symbol, ".P") { symbol[..symbol.len - 2] } else { symbol };
        let outer, outer_ok = json::as_string(json::member(root, "s"));
        let inner, inner_ok = json::as_string(json::member(kline, "s"));
        let period, period_ok = json::as_string(json::member(kline, "i"));
        if !outer_ok || !inner_ok || !period_ok || period != interval || interval.len == 0 ||
           !ws_field_eq(outer, ticker) || !ws_field_eq(inner, ticker) { return false; }
    }
    let t, tok = json::as_i64(json::member(kline, "t"));
    let closed, xok = json::as_bool(json::member(kline, "x"));
    let o, ook = read_ws_decimal(kline, "o");
    let h, hok = read_ws_decimal(kline, "h");
    let l, lok = read_ws_decimal(kline, "l");
    let c, cok = read_ws_decimal(kline, "c");
    let vol, vok = read_ws_decimal(kline, "v");
    if !tok || !xok || !ook || !hok || !lok || !cok || !vok { return false; }
    let tbv, tbok = read_ws_decimal(kline, "V");
    let tcnt, tcok = json::as_i64(json::member(kline, "n"));
    let buy_v = if tbok && tbv >= 0.0 { min(tbv, vol) } else { 0.0 };
    let b = kt_model::OHLCV {
        time:          t,
        open:          o,
        high:          h,
        low:           l,
        close:         c,
        volume:        vol,
        taker_buy_vol: buy_v,
        trade_count:   if tcok && tcnt >= 0 { tcnt } else { 0 },
    };
    if !valid_candle(b) { return false; }
    bar_out = b;
    is_closed_out = closed;
    true
}

// Non-blocking poll for the next WebSocket kline tick.
// Returns: 1 = decoded kline in `bar_out`; 0 = no frame ready; -1 = disconnected/protocol error.
fn ws_stream_poll(st: WsKlineStream&, bar_out: kt_model::OHLCV&, is_closed_out: bool&) -> i32 {
    if !st.connected || st.sock < 0 || !tls::conn_valid(st.tls_conn) { return -1; }

    // Non-blocking read of any buffered/ready bytes
    let events: i32 = if st.want_write { 2 } else { 1 };
    let room = MAX_WS_BUFFER_BYTES - st.recv_buf.len;
    if room > 0 && (tls::pending(st.tls_conn) > 0 || net::poll_multi(st.sock, events, 0, 0, 0) > 0) {
        let rn = tls::read_some(st.tls_conn, st.recv_buf, min(16384, room));
        st.want_write = rn == -3;
        if rn <= 0 && rn != -2 && rn != -3 {
            ws_stream_close(st);
            return -1;
        }
    }

    var frame = ws::Frame { .. };
    while st.recv_buf.len >= 2 {
        let rc = ws::decode_frame(st.recv_buf[..], MAX_WS_FRAME_BYTES, frame);
        if rc == 0 {
            if st.recv_buf.len >= MAX_WS_BUFFER_BYTES { ws_stream_close(st); return -1; }
            return 0;
        }
        if rc < 0 || frame.masked || !frame.fin {
            ws_stream_close(st);
            return -1;
        }
        // Shift remaining bytes in recv_buf
        let rem = st.recv_buf.len - frame.consumed;
        if rem > 0 {
            for i in 0..rem { st.recv_buf[i] = st.recv_buf[frame.consumed + i]; }
        }
        st.recv_buf.resize(rem);
        st.rx_frames += 1;

        if frame.opcode == ws::OP_PING {
            var pong: u8[>..] = [];
            var mask: u8[4] = [0; 4];
            if !random_bytes(mask[..]) { ws_stream_close(st); return -1; }
            ws::encode_frame(ws::OP_PONG, frame.payload[..], true, true, mask, pong);
            if !tls_write_all_ws(st.tls_conn, pong[..]) { ws_stream_close(st); return -1; }
            continue;
        }
        if frame.opcode == ws::OP_CLOSE {
            ws_stream_close(st);
            return -1;
        }
        if frame.opcode == ws::OP_TEXT {
            if parse_binance_ws_kline(frame.payload[..], bar_out, is_closed_out, st.symbol[..], kt_model::binance_interval(st.timeframe[..])) {
                if bar_out.time >= st.last_bar_ms {
                    st.last_bar_ms = bar_out.time;
                    return 1;
                }
            }
        }
    }
    0
}

// ── Real-Time L2 Order Book Diff + AggTrade WebSocket Stream ──

root struct WsOrderflowStream {
    sock:        i64 = -1,
    tls_conn:    tls::Conn = tls::Conn { .. },
    connected:   bool = false,
    is_hl:       bool = false,
    recv_buf:    u8[>..] = [],
    symbol:      u8[..32] = "",
    want_write:  bool = false,
    rx_frames:   i64 = 0,
}

fn ws_orderflow_close(st: WsOrderflowStream&) {
    if st.connected && tls::conn_valid(st.tls_conn) {
        var cframe: u8[>..] = [];
        var mask: u8[4] = [0; 4];
        if random_bytes(mask[..]) {
            ws::encode_close(1000, "bye", true, mask, cframe);
            let _ = tls::write_some(st.tls_conn, cframe[..]);
        }
        tls::conn_close(st.tls_conn, false);
    }
    if st.sock >= 0 { net::close(st.sock); }
    st.sock = -1;
    st.tls_conn = tls::Conn { .. };
    st.connected = false;
    st.is_hl = false;
    st.want_write = false;
    st.rx_frames = 0;
    st.symbol.clear();
    st.recv_buf.clear();
}

// Parse Binance combined or raw `@depth@100ms` diff packet (`e == "depthUpdate"`).
fn parse_binance_ws_depth_diff(
    payload: const u8[:],
    first_u_out: i64&,
    final_u_out: i64&,
    ts_out: i64&,
    bids_out: kt_orderflow::OrderBookLevel[>..]&,
    asks_out: kt_orderflow::OrderBookLevel[>..]&,
) -> bool {
    bids_out.clear();
    asks_out.clear();
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(payload, nodes, decoded);
    guard root else { return false; }
    let data = json::member(root, "data");
    var obj .= root;
    if data { obj .= data; }
    let ev, eok = json::as_string(json::member(obj, "e"));
    if !eok || ev != "depthUpdate" { return false; }
    let fu, fuok = json::as_i64(json::member(obj, "U"));
    let lu, luok = json::as_i64(json::member(obj, "u"));
    let ev_t, tok = json::as_i64(json::member(obj, "E"));
    if !fuok || !luok || fu <= 0 || lu < fu { return false; }
    parse_binance_level_array(json::member(obj, "b"), bids_out);
    parse_binance_level_array(json::member(obj, "a"), asks_out);
    first_u_out = fu;
    final_u_out = lu;
    ts_out = if tok && ev_t > 0 { ev_t } else { 0 };
    true
}

// Parse Binance combined or raw `@aggTrade` frame (`e == "aggTrade"`).
fn parse_binance_ws_agg_trade(payload: const u8[:], tr_out: kt_model::AggTrade&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(payload, nodes, decoded);
    guard root else { return false; }
    let data = json::member(root, "data");
    var obj .= root;
    if data { obj .= data; }
    let ev, eok = json::as_string(json::member(obj, "e"));
    if !eok || ev != "aggTrade" { return false; }
    let aid, aok = json::as_i64(json::member(obj, "a"));
    let px, pxok = read_ws_decimal(obj, "p");
    let qv, qvok = read_ws_decimal(obj, "q");
    let ts, tok = json::as_i64(json::member(obj, "T"));
    let is_bm, mok = json::as_bool(json::member(obj, "m"));
    if !aok || !pxok || !qvok || !tok || !mok || px <= 0.0 || qv <= 0.0 || ts <= 0 { return false; }
    tr_out = kt_model::AggTrade {
        time_ms:        ts,
        price:          px,
        qty:            qv,
        is_buyer_maker: is_bm,
        trade_id:       aid,
    };
    true
}

// Connect combined real-time Binance Spot/Futures `@depth@100ms` + `@aggTrade` stream
// or Hyperliquid `l2Book` + `trades` stream over TLS 1.3 WebSocket.
fn ws_orderflow_connect(st: WsOrderflowStream&, symbol: const u8[:]) -> bool {
    ws_orderflow_close(st);
    if !valid_instrument(symbol) { return false; }
    let is_hl = ends_with(symbol, "-PERP") || find_symbol_info(symbol).provider[..] == "hyperliquid";
    let is_fut = ends_with(symbol, ".P");
    let raw_sym: const u8[:] = if is_fut { symbol[0..(symbol.len - 2)] } else { symbol };
    let host: const u8[:] = if is_hl { "api.hyperliquid.xyz" }
                            else if is_fut { "fstream.binance.com" }
                            else { "data-stream.binance.vision" };
    var nonce: u8[16] = [0; 16];
    if !random_bytes(nonce[..]) { return false; }

    let sock = net::connect_tcp(host, 443, 4000);
    if sock < 0 { return false; }
    let _ = net::set_timeout(sock, 4000, 4000);
    let _ = net::set_nodelay(sock, true);
    let tc = tls::client_open(sock, host, "", "", "", true);
    if !tls::conn_valid(tc) || tls::handshake(tc, 4000) != 1 {
        if tls::conn_valid(tc) { tls::conn_close(tc, true); }
        net::close(sock);
        return false;
    }

    var ws_key: u8[>..] = [];
    base64::encode(ws_key, nonce[..]);
    var req: u8[>..] = [];
    if is_hl {
        req.append("GET /ws HTTP/1.1\r\nHost: ");
    } else {
        req.append("GET /stream?streams=");
        append_lower_ascii(req, raw_sym);
        req.append("@depth@100ms/");
        append_lower_ascii(req, raw_sym);
        req.append("@aggTrade HTTP/1.1\r\nHost: ");
    }
    req.append(host);
    req.append("\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ");
    req.append(ws_key);
    req.append("\r\nSec-WebSocket-Version: 13\r\nUser-Agent: KTrade/0.1\r\n\r\n");

    if !tls_write_all_ws(tc, req[..]) {
        tls::conn_close(tc, true);
        net::close(sock);
        return false;
    }

    var hdr_buf: u8[>..] = [];
    var hdr_end: i64 = -1;
    let deadline = clock_ns() + 4000000000;
    while hdr_buf.len < 8192 && clock_ns() < deadline {
        let rn = tls::read_some(tc, hdr_buf, min(4096, 8192 - hdr_buf.len));
        if rn <= 0 {
            if ws_wait_tls(tc, rn, deadline) { continue; }
            break;
        }
        hdr_end = find_header_end(hdr_buf[..]);
        if hdr_end >= 0 { break; }
    }
    var expected_accept: u8[>..] = [];
    ws::accept_key(ws_key, expected_accept);
    if hdr_end < 0 || !ws_valid_upgrade(hdr_buf[0..hdr_end], expected_accept[..]) {
        tls::conn_close(tc, true);
        net::close(sock);
        return false;
    }

    if is_hl {
        var coin: u8[>..] = [];
        if ends_with(symbol, "-PERP") { coin.append(symbol[0..(symbol.len - 5)]); }
        else { coin.append(symbol); }
        var sub_l2: u8[>..] = [];
        sub_l2.append("{\"method\":\"subscribe\",\"subscription\":{\"type\":\"l2Book\",\"coin\":\"");
        sub_l2.append(coin[..]);
        sub_l2.append("\"}}");
        var sub_tr: u8[>..] = [];
        sub_tr.append("{\"method\":\"subscribe\",\"subscription\":{\"type\":\"trades\",\"coin\":\"");
        sub_tr.append(coin[..]);
        sub_tr.append("\"}}");
        var f1: u8[>..] = [];
        var f2: u8[>..] = [];
        var m1: u8[4] = [0; 4];
        var m2: u8[4] = [0; 4];
        if !random_bytes(m1[..]) || !random_bytes(m2[..]) {
            tls::conn_close(tc, true); net::close(sock); return false;
        }
        ws::encode_frame(ws::OP_TEXT, sub_l2[..], true, true, m1, f1);
        ws::encode_frame(ws::OP_TEXT, sub_tr[..], true, true, m2, f2);
        if !tls_write_all_ws(tc, f1[..]) || !tls_write_all_ws(tc, f2[..]) {
            tls::conn_close(tc, true); net::close(sock); return false;
        }
    }

    st.sock = sock;
    st.tls_conn = tc;
    st.connected = true;
    st.is_hl = is_hl;
    st.symbol.clear(); st.symbol.append(symbol[0..min(symbol.len, 32)]);
    st.recv_buf.clear();
    if hdr_end < hdr_buf.len {
        st.recv_buf.append(hdr_buf[hdr_end..hdr_buf.len]);
    }
    true
}

// Poll one frame from the orderflow stream.
// Returns: 1 = L2 book updated (`ob`), 2 = AggTrade appended (`trades_out`), 0 = idle, -1 = closed/gap.
fn ws_orderflow_poll(
    st: WsOrderflowStream&,
    ob: kt_orderflow::OrderBookL2&,
    trades_out: kt_model::AggTrade[>..]&,
) -> i32 {
    if !st.connected || st.sock < 0 || !tls::conn_valid(st.tls_conn) { return -1; }
    let events: i32 = if st.want_write { 2 } else { 1 };
    let room = MAX_WS_BUFFER_BYTES - st.recv_buf.len;
    if room > 0 && (tls::pending(st.tls_conn) > 0 || net::poll_multi(st.sock, events, 0, 0, 0) > 0) {
        let rn = tls::read_some(st.tls_conn, st.recv_buf, min(16384, room));
        st.want_write = rn == -3;
        if rn <= 0 && rn != -2 && rn != -3 {
            ws_orderflow_close(st);
            return -1;
        }
    }

    var frame = ws::Frame { .. };
    while st.recv_buf.len >= 2 {
        let rc = ws::decode_frame(st.recv_buf[..], MAX_WS_FRAME_BYTES, frame);
        if rc == 0 {
            if st.recv_buf.len >= MAX_WS_BUFFER_BYTES { ws_orderflow_close(st); return -1; }
            return 0;
        }
        if rc < 0 || frame.masked || !frame.fin {
            ws_orderflow_close(st);
            return -1;
        }
        let rem = st.recv_buf.len - frame.consumed;
        if rem > 0 {
            for i in 0..rem { st.recv_buf[i] = st.recv_buf[frame.consumed + i]; }
        }
        st.recv_buf.resize(rem);
        st.rx_frames += 1;

        if frame.opcode == ws::OP_PING {
            var pong: u8[>..] = [];
            var mask: u8[4] = [0; 4];
            if !random_bytes(mask[..]) { ws_orderflow_close(st); return -1; }
            ws::encode_frame(ws::OP_PONG, frame.payload[..], true, true, mask, pong);
            if !tls_write_all_ws(st.tls_conn, pong[..]) { ws_orderflow_close(st); return -1; }
            continue;
        }
        if frame.opcode == ws::OP_CLOSE {
            ws_orderflow_close(st);
            return -1;
        }
        if frame.opcode == ws::OP_TEXT {
            if !st.is_hl {
                var fu: i64 = 0;
                var lu: i64 = 0;
                var ts: i64 = 0;
                var bdiff: kt_orderflow::OrderBookLevel[>..] = [];
                var adiff: kt_orderflow::OrderBookLevel[>..] = [];
                if parse_binance_ws_depth_diff(frame.payload[..], fu, lu, ts, bdiff, adiff) {
                    if kt_orderflow::ob_apply_diff(ob, fu, lu, ts, bdiff[..], adiff[..]) {
                        return 1;
                    }
                    return -1;
                }
                var tr = kt_model::AggTrade { .. };
                if parse_binance_ws_agg_trade(frame.payload[..], tr) {
                    trades_out.push(tr);
                    return 2;
                }
            } else {
                var nodes: json::Node[>..] = [];
                var decoded: u8[>..] = [];
                let root, _ = json::parse(frame.payload[..], nodes, decoded);
                if root {
                    let ch, cok = json::as_string(json::member(root, "channel"));
                    if cok && ch == "l2Book" {
                        // Re-slice raw data object for `parse_hyperliquid_l2_json`
                        let dpos = find_subslice(frame.payload[..], "\"data\":");
                        if dpos >= 0 && dpos + 7 < frame.payload.len {
                            let sub = frame.payload[(dpos + 7)..(frame.payload.len - 1)];
                            if parse_hyperliquid_l2_json(sub, st.symbol[..], ob) {
                                return 1;
                            }
                        }
                    } else if cok && ch == "trades" {
                        let dpos = find_subslice(frame.payload[..], "\"data\":");
                        if dpos >= 0 && dpos + 7 < frame.payload.len {
                            let sub = frame.payload[(dpos + 7)..(frame.payload.len - 1)];
                            var batch: kt_model::AggTrade[>..] = [];
                            if parse_hyperliquid_trades_json(sub, batch) {
                                for tr in batch { trades_out.push(tr); }
                                return 2;
                            }
                        }
                    }
                }
            }
        }
    }
    0
}

fn find_subslice(hay: const u8[:], needle: const u8[:]) -> i64 {
    if needle.len == 0 || needle.len > hay.len { return -1; }
    for i in 0..(hay.len - needle.len + 1) {
        var ok = true;
        for j in 0..needle.len {
            if hay[i + j] != needle[j] { ok = false; break; }
        }
        if ok { return i; }
    }
    -1
}
