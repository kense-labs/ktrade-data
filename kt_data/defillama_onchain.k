// KTrade Data — Free Zero-Key DeFiLlama On-Chain Stablecoin M2 & Chain TVL Feed (P5)
// Endpoints (zero API key required):
//   - https://stablecoins.llama.fi/stablecoins?includePrices=false
//   - https://api.llama.fi/v2/chains

namespace kt_data;

import std;
import json;
import math;
import http.client;
import ktrade_core;
import .live_providers;

struct OnChainChainTvl {
    name:  u8[..24] = "",
    tvl_b: f64 = 0.0,
}

struct OnChainLiquiditySnapshot {
    valid:          bool = false,
    source_label:   u8[..24] = "",
    total_stable_b: f64 = 0.0,
    usdt_dom_pct:   f64 = 0.0,
    usdc_dom_pct:   f64 = 0.0,
    total_tvl_b:    f64 = 0.0,
    top_count:      i64 = 0,
    top_chains:     OnChainChainTvl[5] = [OnChainChainTvl { .. }; 5],
}

fn onchain_top_cap(n: i64) -> i64
    ensures bounded: result >= 0 && result <= 5
{
    if n < 0 { return 0; }
    if n > 5 { return 5; }
    n
}

fn parse_defillama_stablecoins_json(raw: const u8[:], total_b_out: f64&, usdt_dom_out: f64&, usdc_dom_out: f64&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let arr = json::member(root, "peggedAssets");
    guard arr else { return false; }

    var tot: f64 = 0.0;
    var usdt: f64 = 0.0;
    var usdc: f64 = 0.0;
    var it = arr.first;
    while it {
        let sym, sok = json::as_string(json::member(it, "symbol"));
        let circ = json::member(it, "circulating");
        let usd, uok = json::as_f64(json::member(circ, "peggedUSD"));
        if uok && is_finite(usd) && usd > 0.0 {
            tot += usd;
            if sok && sym == "USDT" { usdt += usd; }
            else if sok && sym == "USDC" { usdc += usd; }
        }
        it .= it.next;
    }
    if tot <= 0.0 { return false; }
    total_b_out = tot / 1e9;
    usdt_dom_out = (usdt / tot) * 100.0;
    usdc_dom_out = (usdc / tot) * 100.0;
    true
}

fn parse_defillama_chains_json(raw: const u8[:], total_tvl_b_out: f64&, top_cnt_out: i64&, top_out: OnChainChainTvl[5]&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }

    var tot: f64 = 0.0;
    var all: OnChainChainTvl[>..] = [];
    var it = root.first;
    while it {
        let nm, nok = json::as_string(json::member(it, "name"));
        let tvl, tok = json::as_f64(json::member(it, "tvl"));
        if nok && tok && is_finite(tvl) && tvl > 0.0 {
            tot += tvl;
            var ch = OnChainChainTvl { tvl_b: tvl / 1e9, .. };
            ch.name.append(nm[0..min(nm.len, 24)]);
            all.push(ch);
        }
        it .= it.next;
    }
    if all.len == 0 { return false; }
    // Selection-pick top 5 descending by TVL
    let cap = onchain_top_cap(all.len);
    top_cnt_out = cap;
    var used: bool[>..] = [];
    used.resize(all.len, false);
    for k in 0..cap {
        var best: i64 = -1;
        var bv: f64 = -1.0;
        for i in 0..all.len {
            if !used[i] && all[i].tvl_b > bv { bv = all[i].tvl_b; best = i; }
        }
        if best >= 0 {
            used[best] = true;
            top_out[k] = all[best];
        }
    }
    total_tvl_b_out = tot / 1e9;
    true
}

fn http_get_large_json(url: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var req = http::Request { .. };
    req.method.clear(); req.method.append("GET");
    req.url.clear(); req.url.append(url);
    req.connect_timeout_ms = 5000;
    req.timeout_ms = 12000;
    req.max_response_bytes = 16777216;
    req.headers.append("User-Agent: KTrade/0.1 (Kense)\r\nAccept: application/json\r\n");
    var resp = http::Response { .. };
    var herr: u8[>..] = [];
    if !http::request(req, resp, herr) { return false; }
    if resp.status < 200 || resp.status >= 300 { return false; }
    out.append(resp.body[..]);
    true
}

fn load_defillama_liquidity(live: bool, out: OnChainLiquiditySnapshot&) {
    out = OnChainLiquiditySnapshot { .. };
    if live {
        var b1: u8[>..] = [];
        var b2: u8[>..] = [];
        var ok_st = false;
        var ok_ch = false;
        if http_get_large_json("https://stablecoins.llama.fi/stablecoins?includePrices=false", b1) {
            ok_st = parse_defillama_stablecoins_json(b1[..], out.total_stable_b, out.usdt_dom_pct, out.usdc_dom_pct);
        }
        if http_get_large_json("https://api.llama.fi/v2/chains", b2) {
            ok_ch = parse_defillama_chains_json(b2[..], out.total_tvl_b, out.top_count, out.top_chains);
        }
        if ok_st || ok_ch {
            out.valid = true;
            out.source_label.append("DEFILLAMA LIVE");
            return;
        }
    }
    out.valid = true;
    out.source_label.append("DEFILLAMA DEMO");
    out.total_stable_b = 218.4;
    out.usdt_dom_pct = 64.2;
    out.usdc_dom_pct = 24.8;
    out.total_tvl_b = 114.6;
    out.top_count = 5;
    let names: (const u8[:])[5] = ["Ethereum", "Solana", "Tron", "BSC", "Arbitrum"];
    let tvls:  f64[5] = [62.4, 11.8, 7.6, 5.9, 3.8];
    for i in 0..5 {
        var c = OnChainChainTvl { tvl_b: tvls[i], .. };
        c.name.append(names[i]);
        out.top_chains[i] = c;
    }
}
