// KTrade Data — Free Zero-Key SEC EDGAR XBRL CompanyFacts Financial Statements & Valuation (P4)
// Endpoint: https://data.sec.gov/api/xbrl/companyfacts/CIK<10d>.json (requires descriptive User-Agent, zero key)

namespace kt_data;

import std;
import json;
import math;
import http.client;
import ktrade_core;
import .live_providers;
import .multi_asset_providers;

struct FundamentalQuarter {
    end_date:     u8[..12] = "",
    revenue_m:    f64 = 0.0,
    net_income_m: f64 = 0.0,
    fcf_m:        f64 = 0.0,
    eps:          f64 = 0.0,
}

struct FundamentalSnapshot {
    valid:          bool = false,
    symbol:         u8[..16] = "",
    cik:            u8[..12] = "",
    source_label:   u8[..24] = "",
    price:          f64 = 0.0,
    ttm_revenue_b:  f64 = 0.0,
    ttm_net_inc_b:  f64 = 0.0,
    ttm_fcf_b:      f64 = 0.0,
    ttm_eps:        f64 = 0.0,
    rev_yoy_pct:    f64 = 0.0,
    net_margin_pct: f64 = 0.0,
    pe_ratio:       f64 = 0.0,
    ps_ratio:       f64 = 0.0,
    fcf_yield_pct:  f64 = 0.0,
    cash_b:         f64 = 0.0,
    debt_b:         f64 = 0.0,
    net_cash_b:     f64 = 0.0,
    shares_b:       f64 = 0.0,
    market_cap_b:   f64 = 0.0,
    quarter_count:  i64 = 0,
    quarters:       FundamentalQuarter[8] = [FundamentalQuarter { .. }; 8],
}

// Built-in 26 major US equity SEC CIK table (zero extra ticker-file download required).
fn extended_sec_cik(ticker: const u8[:]) -> const u8[:] {
    let base = ticker_to_sec_cik(ticker);
    if base.len > 0 { return base; }
    if ticker == "INTC" { return "0000050863"; }
    if ticker == "NFLX" { return "0001065280"; }
    if ticker == "AVGO" { return "0001730168"; }
    if ticker == "JPM"  { return "0000019617"; }
    if ticker == "BAC"  { return "0000070858"; }
    if ticker == "V"    { return "0001403161"; }
    if ticker == "MA"   { return "0001141391"; }
    if ticker == "UNH"  { return "0000731766"; }
    if ticker == "XOM"  { return "0000034088"; }
    if ticker == "KO"   { return "0000021344"; }
    if ticker == "COST" { return "0000909832"; }
    if ticker == "DIS"  { return "0001744489"; }
    if ticker == "PLTR" { return "0001321655"; }
    if ticker == "COIN" { return "0001679788"; }
    if ticker == "MSTR" { return "0001050446"; }
    if ticker == "UBER" { return "0001543151"; }
    if ticker == "CRM"  { return "0001108524"; }
    if ticker == "ORCL" { return "0001341439"; }
    ""
}

fn xbrl_quarter_cap(n: i64) -> i64
    ensures bounded: result >= 0 && result <= 8
{
    if n < 0 { return 0; }
    if n > 8 { return 8; }
    n
}

struct XbrlPoint {
    end_ms: i64 = 0,
    end_s:  u8[..12] = "",
    val:    f64 = 0.0,
    is_q:   bool = false,
}

fn sort_xbrl_points(pts: XbrlPoint[>..]&) {
    let n = pts.len;
    var gap = n / 2;
    while gap > 0 {
        for i in gap..n {
            let tmp = pts[i];
            var j = i;
            while j >= gap && pts[j - gap].end_ms > tmp.end_ms {
                pts[j] = pts[j - gap];
                j -= gap;
            }
            pts[j] = tmp;
        }
        gap /= 2;
    }
}

fn contains_char_q(s: const u8[:]) -> bool {
    for c in s { if c == 'Q' { return true; } }
    false
}

// Extract deduplicated quarterly (or annual) series from a single us-gaap/dei XBRL concept node.
fn extract_xbrl_concept(
    scope_node: json::Node?,
    concept: const u8[:],
    unit_key: const u8[:],
    want_quarterly: bool,
    out: XbrlPoint[>..]&,
) -> bool {
    out.clear();
    guard scope_node else { return false; }
    let cnode = json::member(scope_node, concept);
    guard cnode else { return false; }
    let units = json::member(cnode, "units");
    let arr = json::member(units, unit_key);
    guard arr else { return false; }

    var raw_q: XbrlPoint[>..] = [];
    var raw_any: XbrlPoint[>..] = [];
    var it = arr.first;
    while it {
        let form, fok = json::as_string(json::member(it, "form"));
        let end_s, eok = json::as_string(json::member(it, "end"));
        let val, vok = json::as_f64(json::member(it, "val"));
        if fok && eok && vok && is_finite(val) && (form == "10-Q" || form == "10-K") {
            let ts, tok = parse_iso_date_ms(end_s);
            if tok && ts > 0 {
                let frame, frok = json::as_string(json::member(it, "frame"));
                let is_q = frok && contains_char_q(frame);
                var pt = XbrlPoint { end_ms: ts, val: val, is_q: is_q, .. };
                pt.end_s.append(end_s[0..min(end_s.len, 10)]);
                if is_q { raw_q.push(pt); }
                raw_any.push(pt);
            }
        }
        it .= it.next;
    }

    let chosen = if want_quarterly && raw_q.len >= 4 { raw_q[..] } else { raw_any[..] };
    if chosen.len == 0 { return false; }
    var tmp: XbrlPoint[>..] = [];
    for p in chosen { tmp.push(p); }
    sort_xbrl_points(tmp);

    // Deduplicate identical end_ms (keep latest filing value)
    for p in tmp {
        if out.len > 0 && out[out.len - 1].end_ms == p.end_ms {
            out[out.len - 1] = p;
        } else {
            out.push(p);
        }
    }
    out.len > 0
}

fn extract_xbrl_any(
    scope_node: json::Node?,
    c0: const u8[:],
    c1: const u8[:],
    c2: const u8[:],
    unit_key: const u8[:],
    want_quarterly: bool,
    out: XbrlPoint[>..]&,
) -> bool {
    out.clear();
    let names: (const u8[:])[3] = [c0, c1, c2];
    var best_ms: i64 = -1;
    var cand: XbrlPoint[>..] = [];
    for nm in names {
        if nm.len == 0 { continue; }
        if extract_xbrl_concept(scope_node, nm, unit_key, want_quarterly, cand) && cand.len > 0 {
            let last_ms = cand[cand.len - 1].end_ms;
            if last_ms > best_ms {
                best_ms = last_ms;
                out.clear();
                for p in cand { out.push(p); }
            }
        }
    }
    out.len > 0
}

fn xbrl_latest_val(pts: const XbrlPoint[:]) -> f64 {
    if pts.len == 0 { return 0.0; }
    pts[pts.len - 1].val
}

fn xbrl_ttm_sum(pts: const XbrlPoint[:]) -> f64 {
    if pts.len == 0 { return 0.0; }
    if pts.len >= 4 && pts[pts.len - 1].is_q {
        var s: f64 = 0.0;
        for k in 0..4 { s += pts[pts.len - 1 - k].val; }
        return s;
    }
    pts[pts.len - 1].val
}

fn parse_sec_companyfacts_json(
    raw: const u8[:],
    symbol: const u8[:],
    cik: const u8[:],
    price: f64,
    out: FundamentalSnapshot&,
) -> bool {
    out = FundamentalSnapshot { price: price, .. };
    out.symbol.append(symbol[0..min(symbol.len, 16)]);
    out.cik.append(cik[0..min(cik.len, 12)]);

    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }
    let facts = json::member(root, "facts");
    guard facts else { return false; }
    let gaap = json::member(facts, "us-gaap");
    let dei  = json::member(facts, "dei");

    var rev_pts: XbrlPoint[>..] = [];
    var ni_pts:  XbrlPoint[>..] = [];
    var eps_pts: XbrlPoint[>..] = [];
    var ocf_pts: XbrlPoint[>..] = [];
    var cap_pts: XbrlPoint[>..] = [];
    var csh_pts: XbrlPoint[>..] = [];
    var dbt_pts: XbrlPoint[>..] = [];
    var shr_pts: XbrlPoint[>..] = [];

    let has_rev = extract_xbrl_any(gaap, "RevenueFromContractWithCustomerExcludingAssessedTax", "Revenues", "SalesRevenueNet", "USD", true, rev_pts);
    let has_ni  = extract_xbrl_any(gaap, "NetIncomeLoss", "", "", "USD", true, ni_pts);
    if !has_rev && !has_ni { return false; }
    let _ = extract_xbrl_any(gaap, "EarningsPerShareDiluted", "EarningsPerShareBasic", "", "USD/shares", true, eps_pts);
    let _ = extract_xbrl_any(gaap, "NetCashProvidedByUsedInOperatingActivities", "", "", "USD", true, ocf_pts);
    let _ = extract_xbrl_any(gaap, "PaymentsToAcquirePropertyPlantAndEquipment", "", "", "USD", true, cap_pts);
    let _ = extract_xbrl_any(gaap, "CashAndCashEquivalentsAtCarryingValue", "CashCashEquivalentsAndShortTermInvestments", "", "USD", false, csh_pts);
    let _ = extract_xbrl_any(gaap, "LongTermDebtNoncurrent", "LongTermDebt", "", "USD", false, dbt_pts);
    if !extract_xbrl_any(dei, "EntityCommonStockSharesOutstanding", "", "", "shares", false, shr_pts) {
        let _ = extract_xbrl_any(gaap, "CommonStockSharesOutstanding", "WeightedAverageNumberOfDilutedSharesOutstanding", "", "shares", false, shr_pts);
    }

    let ttm_rev = xbrl_ttm_sum(rev_pts[..]);
    let ttm_ni  = xbrl_ttm_sum(ni_pts[..]);
    let ttm_ocf = xbrl_ttm_sum(ocf_pts[..]);
    let ttm_cap = xbrl_ttm_sum(cap_pts[..]);
    let ttm_fcf = ttm_ocf - abs(ttm_cap);
    let ttm_eps = xbrl_ttm_sum(eps_pts[..]);
    let cash_v  = xbrl_latest_val(csh_pts[..]);
    let debt_v  = xbrl_latest_val(dbt_pts[..]);
    let shrs_v  = xbrl_latest_val(shr_pts[..]);

    out.ttm_revenue_b = ttm_rev / 1e9;
    out.ttm_net_inc_b = ttm_ni / 1e9;
    out.ttm_fcf_b     = ttm_fcf / 1e9;
    out.ttm_eps       = ttm_eps;
    out.cash_b        = cash_v / 1e9;
    out.debt_b        = debt_v / 1e9;
    out.net_cash_b    = (cash_v - debt_v) / 1e9;
    out.shares_b      = shrs_v / 1e9;

    if ttm_rev > 1e-6 {
        out.net_margin_pct = (ttm_ni / ttm_rev) * 100.0;
    }
    if rev_pts.len >= 5 {
        let cur = rev_pts[rev_pts.len - 1].val;
        let prev = rev_pts[rev_pts.len - 5].val;
        if prev > 1e-6 { out.rev_yoy_pct = ((cur - prev) / prev) * 100.0; }
    }
    if price > 0.0 && shrs_v > 1e3 {
        let mcap = price * shrs_v;
        out.market_cap_b = mcap / 1e9;
        if ttm_ni > 1e3 { out.pe_ratio = mcap / ttm_ni; }
        else if ttm_eps > 1e-6 { out.pe_ratio = price / ttm_eps; }
        if ttm_rev > 1e3 { out.ps_ratio = mcap / ttm_rev; }
        if mcap > 1e3 { out.fcf_yield_pct = (ttm_fcf / mcap) * 100.0; }
    } else if price > 0.0 && ttm_eps > 1e-6 {
        out.pe_ratio = price / ttm_eps;
    }

    // Populate up to last 8 quarters
    let qn = xbrl_quarter_cap(rev_pts.len);
    out.quarter_count = qn;
    let r_start = rev_pts.len - qn;
    for k in 0..qn {
        let rp = rev_pts[r_start + k];
        var q = FundamentalQuarter { revenue_m: rp.val / 1e6, .. };
        q.end_date.append(rp.end_s[..]);
        for np in ni_pts { if np.end_ms == rp.end_ms { q.net_income_m = np.val / 1e6; break; } }
        var ocf_m: f64 = 0.0; var cap_m: f64 = 0.0;
        for op in ocf_pts { if op.end_ms == rp.end_ms { ocf_m = op.val / 1e6; break; } }
        for cp in cap_pts { if cp.end_ms == rp.end_ms { cap_m = abs(cp.val) / 1e6; break; } }
        q.fcf_m = ocf_m - cap_m;
        for ep in eps_pts { if ep.end_ms == rp.end_ms { q.eps = ep.val; break; } }
        out.quarters[k] = q;
    }
    out.valid = true;
    true
}

fn fetch_sec_fundamentals(ticker: const u8[:], price: f64, out: FundamentalSnapshot&, err: u8[>..]&) -> bool {
    err.clear();
    let cik = extended_sec_cik(ticker);
    if cik.len == 0 {
        err.append("No SEC CIK for symbol");
        return false;
    }
    var url: u8[>..] = [];
    url.append("https://data.sec.gov/api/xbrl/companyfacts/CIK");
    url.append(cik);
    url.append(".json");

    var req = http::Request { .. };
    req.method.clear(); req.method.append("GET");
    req.url.clear(); req.url.append(url[..]);
    req.connect_timeout_ms = 6000;
    req.timeout_ms = 18000;
    req.max_response_bytes = 33554432; // Large filers (AAPL/NVDA) companyfacts can exceed 12MB
    req.headers.append("User-Agent: KTrade/0.1 (contact@kense.ai)\r\nAccept: application/json\r\n");

    var resp = http::Response { .. };
    var herr: u8[>..] = [];
    if !http::request(req, resp, herr) {
        err.append(herr[..]);
        return false;
    }
    if resp.status < 200 || resp.status >= 300 {
        err.append("SEC HTTP "); format(err, resp.status);
        return false;
    }
    if !parse_sec_companyfacts_json(resp.body[..], ticker, cik, price, out) {
        err.append("Failed to parse SEC XBRL companyfacts");
        return false;
    }
    out.source_label.clear(); out.source_label.append("SEC XBRL LIVE");
    true
}

fn fill_demo_fundamentals(ticker: const u8[:], cik: const u8[:], price: f64, out: FundamentalSnapshot&) {
    out = FundamentalSnapshot { valid: true, price: if price > 0.0 { price } else { 140.0 }, .. };
    out.symbol.append(ticker[0..min(ticker.len, 16)]);
    out.cik.append(cik[0..min(cik.len, 12)]);
    out.source_label.append("SEC XBRL DEMO");
    let scale = if ticker == "AAPL" { 3.1 } else if ticker == "MSFT" { 2.0 } else { 1.0 };
    let revs: f64[8] = [22100.0, 26040.0, 30040.0, 35080.0, 39330.0, 44060.0, 47200.0, 51500.0];
    let dts: (const u8[:])[8] = ["2024-01-28", "2024-04-28", "2024-07-28", "2024-10-27", "2025-01-26", "2025-04-27", "2025-07-27", "2025-10-26"];
    out.quarter_count = 8;
    for i in 0..8 {
        let rm = revs[i] * scale;
        var q = FundamentalQuarter { revenue_m: rm, net_income_m: rm * 0.52, fcf_m: rm * 0.46, eps: (rm * 0.52) / 24500.0, .. };
        q.end_date.append(dts[i]);
        out.quarters[i] = q;
    }
    out.ttm_revenue_b = (revs[4] + revs[5] + revs[6] + revs[7]) * scale / 1000.0;
    out.ttm_net_inc_b = out.ttm_revenue_b * 0.52;
    out.ttm_fcf_b = out.ttm_revenue_b * 0.46;
    out.rev_yoy_pct = ((revs[7] - revs[3]) / revs[3]) * 100.0;
    out.net_margin_pct = 52.0;
    out.shares_b = 24.5;
    out.ttm_eps = out.ttm_net_inc_b / out.shares_b;
    out.cash_b = 38.5 * scale;
    out.debt_b = 9.7 * scale;
    out.net_cash_b = out.cash_b - out.debt_b;
    out.market_cap_b = out.price * out.shares_b;
    if out.ttm_net_inc_b > 0.0 { out.pe_ratio = out.market_cap_b / out.ttm_net_inc_b; }
    if out.ttm_revenue_b > 0.0 { out.ps_ratio = out.market_cap_b / out.ttm_revenue_b; }
    if out.market_cap_b > 0.0 { out.fcf_yield_pct = (out.ttm_fcf_b / out.market_cap_b) * 100.0; }
}

fn load_fundamentals_with_fallback(ticker: const u8[:], price: f64, live: bool, out: FundamentalSnapshot&) {
    let cik = extended_sec_cik(ticker);
    if cik.len == 0 {
        out = FundamentalSnapshot { valid: false, price: price, .. };
        out.symbol.append(ticker[0..min(ticker.len, 16)]);
        out.source_label.append("NON-EQUITY");
        return;
    }
    if live {
        var err: u8[>..] = [];
        if fetch_sec_fundamentals(ticker, price, out, err) { return; }
    }
    fill_demo_fundamentals(ticker, cik, price, out);
}
