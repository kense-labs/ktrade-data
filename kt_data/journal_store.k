// KTrade Data — Atomic Local Paper Account & Trade Journal Store (`~/.config/ktrade/paper_journal.json`)
// Persists Paper/Replay OMS cash, margin, open positions, working orders, and trade journal
// via atomic write-and-rename (`write_file_atomic`), plus CSV export for review.

namespace kt_store;

import std;
import json;
import os;
import math;
import ktrade_core;
import .persistence;

fn default_journal_path(out: u8[>..]&) -> bool {
    out.clear();
    var home: u8[>..] = [];
    if !env("HOME", home) || home.len == 0 { return false; }
    out.append(home[..]);
    out.append("/.config/ktrade/paper_journal.json");
    true
}

fn order_kind_code(k: kt_exec::OrderKind) -> i32 {
    match k { Market => 0, Limit => 1, Stop => 2, StopLimit => 3 }
}

fn order_kind_from_code(c: i64) -> kt_exec::OrderKind {
    if c == 1 { return kt_exec::OrderKind.Limit; }
    if c == 2 { return kt_exec::OrderKind.Stop; }
    if c == 3 { return kt_exec::OrderKind.StopLimit; }
    kt_exec::OrderKind.Market
}

fn serialize_paper_account_json(acc: const kt_exec::PaperAccount&, out: u8[>..]&) {
    out.clear();
    out.append("{\"version\":1,\"cashCents\":"); format(out, acc.cash_cents);
    out.append(",\"marginCents\":"); format(out, acc.margin_cents);
    out.append(",\"peakEqCents\":"); format(out, acc.peak_eq_cents);
    out.append(",\"dayStartCents\":"); format(out, acc.day_start_cents);
    out.append(",\"leverage\":"); kt_format::format_fixed(out, acc.leverage, 2);
    out.append(",\"nextOrderId\":"); format(out, acc.next_order_id);
    out.append(",\"nextOcoId\":"); format(out, acc.next_oco_id);
    out.append(",\"nextTradeId\":"); format(out, acc.next_trade_id);

    out.append(",\"positions\":[");
    var first_p = true;
    for p in acc.positions {
        if p.side == 0 { continue; }
        if !first_p { out.push(','); }
        first_p = false;
        out.append("{\"symbol\":"); json::format_string(out, p.symbol[..]);
        out.append(",\"side\":"); format(out, p.side);
        out.append(",\"qty\":"); kt_format::format_fixed(out, p.qty, 8);
        out.append(",\"avgEntry\":"); kt_format::format_fixed(out, p.avg_entry, 6);
        out.append(",\"margin\":"); kt_format::format_fixed(out, p.margin_locked, 4);
        out.append(",\"entryFee\":"); kt_format::format_fixed(out, p.entry_fee, 4);
        out.append(",\"liqPrice\":"); kt_format::format_fixed(out, p.liq_price, 6);
        out.append(",\"entryMs\":"); format(out, p.entry_time_ms);
        out.append(",\"initRisk\":"); kt_format::format_fixed(out, p.init_risk_amt, 4);
        out.push('}');
    }

    out.append("],\"orders\":[");
    var first_o = true;
    for o in acc.orders {
        let is_w = match o.status { Working => true, _ => false };
        if !is_w { continue; }
        if !first_o { out.push(','); }
        first_o = false;
        out.append("{\"id\":"); format(out, o.id);
        out.append(",\"oco\":"); format(out, o.oco_group_id);
        out.append(",\"symbol\":"); json::format_string(out, o.symbol[..]);
        out.append(",\"buy\":"); out.append(match o.side { Buy => "true", Sell => "false" });
        out.append(",\"kind\":"); format(out, order_kind_code(o.kind));
        out.append(",\"qty\":"); kt_format::format_fixed(out, o.qty, 8);
        out.append(",\"limit\":"); kt_format::format_fixed(out, o.limit_price, 6);
        out.append(",\"stop\":"); kt_format::format_fixed(out, o.stop_price, 6);
        out.append(",\"ro\":"); out.append(if o.reduce_only { "true" } else { "false" });
        out.append(",\"tag\":"); json::format_string(out, o.tag[..]);
        out.push('}');
    }

    out.append("],\"journal\":[");
    for i in 0..acc.journal.len {
        if i > 0 { out.push(','); }
        let j = acc.journal[i];
        out.append("{\"id\":"); format(out, j.trade_id);
        out.append(",\"symbol\":"); json::format_string(out, j.symbol[..]);
        out.append(",\"tf\":"); json::format_string(out, j.timeframe[..]);
        out.append(",\"side\":"); format(out, j.side);
        out.append(",\"entryMs\":"); format(out, j.entry_time_ms);
        out.append(",\"exitMs\":"); format(out, j.exit_time_ms);
        out.append(",\"entryPx\":"); kt_format::format_fixed(out, j.entry_price, 6);
        out.append(",\"exitPx\":"); kt_format::format_fixed(out, j.exit_price, 6);
        out.append(",\"qty\":"); kt_format::format_fixed(out, j.qty, 8);
        out.append(",\"fees\":"); kt_format::format_fixed(out, j.fees_paid, 4);
        out.append(",\"netPnl\":"); kt_format::format_fixed(out, j.net_pnl, 4);
        out.append(",\"rMult\":"); kt_format::format_fixed(out, j.r_multiple, 3);
        out.append(",\"mae\":"); kt_format::format_fixed(out, j.mae_pct, 3);
        out.append(",\"mfe\":"); kt_format::format_fixed(out, j.mfe_pct, 3);
        out.append(",\"eff\":"); kt_format::format_fixed(out, j.capture_eff, 3);
        out.append(",\"reason\":"); json::format_string(out, j.exit_reason[..]);
        out.append(",\"recipe\":"); json::format_string(out, j.recipe_uri[..]);
        out.push('}');
    }
    out.append("]}");
}

fn deserialize_paper_account_json(raw: const u8[:], acc: kt_exec::PaperAccount&) -> bool {
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(raw, nodes, decoded);
    guard root else { return false; }

    let ver, vok = json::as_i64(json::member(root, "version"));
    let cash, cok = json::as_i64(json::member(root, "cashCents"));
    let marg, mok = json::as_i64(json::member(root, "marginCents"));
    if !vok || ver != 1 || !cok || !mok || cash < 0 || marg < 0 { return false; }

    acc.cash_cents = cash;
    acc.margin_cents = marg;
    let pk, pkok = json::as_i64(json::member(root, "peakEqCents"));
    acc.peak_eq_cents = if pkok && pk >= 0 { pk } else { cash + marg };
    let ds, dsok = json::as_i64(json::member(root, "dayStartCents"));
    acc.day_start_cents = if dsok && ds >= 0 { ds } else { cash + marg };
    let lv, lvok = json::as_f64(json::member(root, "leverage"));
    if lvok && lv >= 1.0 && lv <= 20.0 { acc.leverage = lv; }
    let no, nook = json::as_i64(json::member(root, "nextOrderId"));
    if nook && no >= 1 { acc.next_order_id = no; }
    let noco, nocok = json::as_i64(json::member(root, "nextOcoId"));
    if nocok && noco >= 1 { acc.next_oco_id = noco; }
    let nt, ntok = json::as_i64(json::member(root, "nextTradeId"));
    if ntok && nt >= 1 { acc.next_trade_id = nt; }

    acc.positions.clear();
    let parr = json::member(root, "positions");
    if parr {
        var pn = parr.first;
        while pn && acc.positions.len < 64 {
            let sym, sok = json::as_string(json::member(pn, "symbol"));
            let sd, sdok = json::as_i64(json::member(pn, "side"));
            let q, qok = json::as_f64(json::member(pn, "qty"));
            let ae, aeok = json::as_f64(json::member(pn, "avgEntry"));
            if sok && sdok && qok && aeok && q > 0.0 && ae > 0.0 {
                var pos = kt_exec::PaperPosition { side: sd as i32, qty: q, avg_entry: ae, .. };
                kt_model::copy_str32(pos.symbol, sym);
                let mg, mgok = json::as_f64(json::member(pn, "margin")); if mgok { pos.margin_locked = mg; }
                let ef, efok = json::as_f64(json::member(pn, "entryFee")); if efok { pos.entry_fee = ef; }
                let lq, lqok = json::as_f64(json::member(pn, "liqPrice")); if lqok { pos.liq_price = lq; }
                let em, emok = json::as_i64(json::member(pn, "entryMs")); if emok { pos.entry_time_ms = em; }
                let ir, irok = json::as_f64(json::member(pn, "initRisk")); if irok { pos.init_risk_amt = ir; }
                acc.positions.push(pos);
            }
            pn .= pn.next;
        }
    }

    acc.orders.clear();
    let oarr = json::member(root, "orders");
    if oarr {
        var on = oarr.first;
        while on && acc.orders.len < 128 {
            let id, idok = json::as_i64(json::member(on, "id"));
            let sym, sok = json::as_string(json::member(on, "symbol"));
            let buy, bok = json::as_bool(json::member(on, "buy"));
            let knd, kok = json::as_i64(json::member(on, "kind"));
            let q, qok = json::as_f64(json::member(on, "qty"));
            if idok && sok && bok && kok && qok && q > 0.0 {
                var ord = kt_exec::PaperOrder {
                    id: id,
                    side: if buy { kt_exec::OrderSide.Buy } else { kt_exec::OrderSide.Sell },
                    kind: order_kind_from_code(knd),
                    status: kt_exec::OrderStatus.Working,
                    qty: q,
                    ..
                };
                kt_model::copy_str32(ord.symbol, sym);
                let oco, ocok = json::as_i64(json::member(on, "oco")); if ocok { ord.oco_group_id = oco; }
                let lm, lmok = json::as_f64(json::member(on, "limit")); if lmok { ord.limit_price = lm; }
                let st, stok = json::as_f64(json::member(on, "stop")); if stok { ord.stop_price = st; }
                let ro, rook = json::as_bool(json::member(on, "ro")); if rook { ord.reduce_only = ro; }
                let tg, tgok = json::as_string(json::member(on, "tag")); if tgok { ord.tag.append(tg[0..min(tg.len, 24)]); }
                acc.orders.push(ord);
            }
            on .= on.next;
        }
    }

    acc.journal.clear();
    let jarr = json::member(root, "journal");
    if jarr {
        var jn = jarr.first;
        while jn && acc.journal.len < 512 {
            let id, idok = json::as_i64(json::member(jn, "id"));
            let sym, sok = json::as_string(json::member(jn, "symbol"));
            if idok && sok {
                var je = kt_exec::JournalEntry { trade_id: id, .. };
                kt_model::copy_str32(je.symbol, sym);
                let tf, tfok = json::as_string(json::member(jn, "tf")); if tfok { je.timeframe.append(tf[0..min(tf.len, 16)]); }
                let sd, sdok = json::as_i64(json::member(jn, "side")); if sdok { je.side = sd as i32; }
                let em, emok = json::as_i64(json::member(jn, "entryMs")); if emok { je.entry_time_ms = em; }
                let xm, xmok = json::as_i64(json::member(jn, "exitMs")); if xmok { je.exit_time_ms = xm; }
                let ep, epok = json::as_f64(json::member(jn, "entryPx")); if epok { je.entry_price = ep; }
                let xp, xpok = json::as_f64(json::member(jn, "exitPx")); if xpok { je.exit_price = xp; }
                let q, qok = json::as_f64(json::member(jn, "qty")); if qok { je.qty = q; }
                let fe, feok = json::as_f64(json::member(jn, "fees")); if feok { je.fees_paid = fe; }
                let np, npok = json::as_f64(json::member(jn, "netPnl")); if npok { je.net_pnl = np; }
                let rm, rmok = json::as_f64(json::member(jn, "rMult")); if rmok { je.r_multiple = rm; }
                let ma, maok = json::as_f64(json::member(jn, "mae")); if maok { je.mae_pct = ma; }
                let mf, mfok = json::as_f64(json::member(jn, "mfe")); if mfok { je.mfe_pct = mf; }
                let ef, efok = json::as_f64(json::member(jn, "eff")); if efok { je.capture_eff = ef; }
                let rs, rsok = json::as_string(json::member(jn, "reason")); if rsok { je.exit_reason.append(rs[0..min(rs.len, 16)]); }
                let rc, rcok = json::as_string(json::member(jn, "recipe")); if rcok { je.recipe_uri.append(rc[0..min(rc.len, 160)]); }
                acc.journal.push(je);
            }
            jn .= jn.next;
        }
    }
    true
}

fn save_paper_account_atomic(path: const u8[:], acc: const kt_exec::PaperAccount&) -> bool {
    if path.len == 0 { return false; }
    var dir: u8[>..] = [];
    if parent_dir_of(path, dir) {
        let _ = make_dir_all(dir[..]);
    }
    var buf: u8[>..] = [];
    serialize_paper_account_json(acc, buf);
    write_file_atomic(path, buf[..])
}

fn load_paper_account_file(path: const u8[:], acc: kt_exec::PaperAccount&) -> bool {
    if path.len == 0 || !file_exists(path) { return false; }
    let size = stat_size(path, true);
    if size <= 0 || size > 4194304 { return false; }
    var raw: u8[>..] = [];
    if !read_file(path, raw) { return false; }
    deserialize_paper_account_json(raw[..], acc)
}

fn export_journal_csv(acc: const kt_exec::PaperAccount&, out: u8[>..]&) {
    out.clear();
    out.append("trade_id,symbol,tf,side,entry_price,exit_price,qty,fees,net_pnl,r_multiple,mae_pct,mfe_pct,capture_eff,exit_reason,recipe_uri\n");
    for j in acc.journal {
        format(out, j.trade_id); out.push(',');
        out.append(j.symbol[..]); out.push(',');
        out.append(j.timeframe[..]); out.push(',');
        out.append(if j.side == 1 { "LONG" } else { "SHORT" }); out.push(',');
        kt_format::format_fixed(out, j.entry_price, 4); out.push(',');
        kt_format::format_fixed(out, j.exit_price, 4); out.push(',');
        kt_format::format_fixed(out, j.qty, 6); out.push(',');
        kt_format::format_fixed(out, j.fees_paid, 2); out.push(',');
        kt_format::format_fixed(out, j.net_pnl, 2); out.push(',');
        kt_format::format_fixed(out, j.r_multiple, 2); out.push(',');
        kt_format::format_fixed(out, j.mae_pct, 2); out.push(',');
        kt_format::format_fixed(out, j.mfe_pct, 2); out.push(',');
        kt_format::format_fixed(out, j.capture_eff, 2); out.push(',');
        out.append(j.exit_reason[..]); out.push(',');
        out.append(j.recipe_uri[..]); out.push('\n');
    }
}
