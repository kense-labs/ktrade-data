import ktrade_core;
import ktrade_data from "..";

fn test_unified_fetch_and_persistence() {
    var bars: kt_model::OHLCV[>..] = [];
    var src: u8[>..] = [];
    assert(kt_data::fetch_bars_unified("BTCUSDT", "1h", 120, false, true, bars, src));
    assert(bars.len == 120 && src[..] == "DEMO FIXTURE");

    // Persistence round-trip
    var st = kt_store::PersistedState { .. };
    var ds = kt_draw::DrawingStore { .. };
    var js: u8[>..] = [];
    kt_store::serialize_workspace_json(st, ds, js);
    var st2 = kt_store::PersistedState { .. };
    var ds2 = kt_draw::DrawingStore { .. };
    assert(kt_store::deserialize_workspace_json(js[..], st2, ds2));
    assert(st2.active_symbol[..] == "BTCUSDT");
}

fn test_microstructure_and_multi_asset_parsers() {
    // 1. Binance kline taker_buy_vol + trade_count parsing
    let bk = "[[1700000000000,\"100.0\",\"105.0\",\"99.0\",\"104.0\",\"500.0\",1700003599999,\"51000.0\",1234,\"340.0\",\"34680.0\",\"0\"]]";
    var kbars: kt_model::OHLCV[>..] = [];
    assert(kt_data::parse_binance_klines(bk, kbars));
    assert(kbars.len == 1 && kbars[0].trade_count == 1234 && abs(kbars[0].taker_buy_vol - 340.0) < 1e-9);

    // 2. Binance L2 Depth + WS Diff + AggTrades
    let bd = "{\"lastUpdateId\":500,\"bids\":[[\"100.00\",\"12.5\"],[\"99.50\",\"4.0\"]],\"asks\":[[\"100.50\",\"3.0\"],[\"101.00\",\"8.0\"]]}";
    var ob = kt_orderflow::OrderBookL2 { .. };
    assert(kt_data::parse_binance_depth_json(bd, "BTCUSDT", ob));
    assert(ob.synced && ob.bid_count == 2 && ob.ask_count == 2 && kt_orderflow::ob_best_bid(ob) == 100.0);

    let ws_diff = "{\"stream\":\"btcusdt@depth@100ms\",\"data\":{\"e\":\"depthUpdate\",\"E\":1700000001000,\"s\":\"BTCUSDT\",\"U\":501,\"u\":502,\"b\":[[\"100.25\",\"6.0\"]],\"a\":[[\"100.50\",\"0.0\"]]}}";
    var fu: i64 = 0; var lu: i64 = 0; var ts: i64 = 0;
    var bdiff: kt_orderflow::OrderBookLevel[>..] = [];
    var adiff: kt_orderflow::OrderBookLevel[>..] = [];
    assert(kt_data::parse_binance_ws_depth_diff(ws_diff, fu, lu, ts, bdiff, adiff));
    assert(fu == 501 && lu == 502 && kt_orderflow::ob_apply_diff(ob, fu, lu, ts, bdiff[..], adiff[..]));
    assert(kt_orderflow::ob_best_bid(ob) == 100.25 && kt_orderflow::ob_best_ask(ob) == 101.0);

    let ws_tr = "{\"stream\":\"btcusdt@aggTrade\",\"data\":{\"e\":\"aggTrade\",\"a\":99,\"p\":\"100.25\",\"q\":\"1.75\",\"T\":1700000002000,\"m\":false}}";
    var tr = kt_model::AggTrade { .. };
    assert(kt_data::parse_binance_ws_agg_trade(ws_tr, tr));
    assert(tr.trade_id == 99 && !tr.is_buyer_maker && abs(tr.qty - 1.75) < 1e-9);

    // 3. Hyperliquid L2, Trades, Funding & MetaAssetCtx
    let hl_l2 = "{\"coin\":\"BTC\",\"time\":1700000000000,\"levels\":[[{\"px\":\"49398.0\",\"sz\":\"4.5\",\"n\":10}],[{\"px\":\"49399.0\",\"sz\":\"2.0\",\"n\":5}]]}";
    var hob = kt_orderflow::OrderBookL2 { .. };
    assert(kt_data::parse_hyperliquid_l2_json(hl_l2, "BTC-PERP", hob));
    assert(hob.synced && kt_orderflow::ob_best_bid(hob) == 49398.0 && kt_orderflow::ob_best_ask(hob) == 49399.0);

    let hl_ctx = "[{\"universe\":[{\"name\":\"BTC\"},{\"name\":\"ETH\"}]},[{\"funding\":\"0.0000125\",\"openInterest\":\"14500.5\",\"oraclePx\":\"50000.0\",\"markPx\":\"50010.0\",\"premium\":\"0.0002\"},{\"funding\":\"0.00001\",\"openInterest\":\"90000\",\"oraclePx\":\"2500\",\"markPx\":\"2501\",\"premium\":\"0.0004\"}]]";
    var snap = kt_model::DerivativePoint { .. };
    assert(kt_data::parse_hyperliquid_meta_ctx_json(hl_ctx, "BTC", snap));
    assert(abs(snap.open_interest - 14500.5) < 1e-6 && abs(snap.basis_bps - 2.0) < 1e-6);

    // 4. Yahoo Finance v8 Equities JSON
    let yj = "{\"chart\":{\"result\":[{\"timestamp\":[1700000000,1700086400],\"indicators\":{\"quote\":[{\"open\":[140.0,141.0],\"high\":[143.0,145.0],\"low\":[139.0,140.5],\"close\":[141.5,144.2],\"volume\":[1000000,1200000]}]}}]}}";
    var ybars: kt_model::OHLCV[>..] = [];
    assert(kt_data::parse_yahoo_chart_json(yj, ybars));
    assert(ybars.len == 2 && abs(ybars[1].close - 144.2) < 1e-9);

    // 5. FRED Macro CSV
    let fcsv = "observation_date,DGS10\n2026-12-18,4.98\n2026-12-19,.\n2026-12-21,5.02\n";
    var fbars: kt_model::OHLCV[>..] = [];
    assert(kt_data::parse_fred_csv(fcsv, 100, fbars));
    assert(fbars.len == 2 && abs(fbars[1].close - 5.02) < 1e-9);

    // 6. Frankfurter FX JSON
    let fxj = "{\"amount\":1.0,\"base\":\"EUR\",\"rates\":{\"2026-12-23\":{\"USD\":1.069},\"2026-12-24\":{\"USD\":1.072}}}";
    var fxbars: kt_model::OHLCV[>..] = [];
    assert(kt_data::parse_frankfurter_series_json(fxj, "USD", false, fxbars));
    assert(fxbars.len == 2 && abs(fxbars[1].close - 1.072) < 1e-9);

    // 7. SEC EDGAR Filings -> TimelineMark
    let sec = "{\"filings\":{\"recent\":{\"form\":[\"10-Q\",\"4\",\"10-K\"],\"filingDate\":[\"2026-11-20\",\"2026-11-10\",\"2026-02-26\"],\"primaryDocDescription\":[\"Q3 10-Q\",\"Form 4\",\"FY26 10-K\"]}}}";
    var marks: kt_model::TimelineMark[>..] = [];
    assert(kt_data::parse_sec_submissions_json(sec, 10, marks));
    assert(marks.len == 2 && marks[0].label[..] == "10-Q" && marks[1].label[..] == "10-K");

    // 8. P3 Formula Spread Chart routing + Atomic Paper Journal round-trip & CSV export
    var fsp: kt_model::OHLCV[>..] = [];
    var fsrc: u8[>..] = [];
    assert(kt_data::fetch_bars_unified("ETHUSDT/BTCUSDT", "1h", 120, false, true, fsp, fsrc));
    assert(fsp.len == 120 && fsrc[..] == "FORMULA DEMO" && fsp[0].close > 0.0);

    var acc = kt_exec::PaperAccount { .. };
    kt_exec::oms_reset_account(acc, 10000.0);
    let oid = kt_exec::oms_submit_bracket_sized(acc, "BTCUSDT", "1h", true, 100.0, 98.0, 104.0, 5, 1700000000000);
    assert(oid > 0);
    let tp_bar = kt_model::OHLCV { time: 1700003600000, open: 100.5, high: 105.0, low: 99.5, close: 104.5, volume: 200.0, .. };
    kt_exec::oms_step_bar(acc, "BTCUSDT", "1h", tp_bar, 6, false, 6);
    assert(acc.journal.len == 1);

    let jpath = "/tmp/ktrade_p3_journal_test.json";
    assert(kt_store::save_paper_account_atomic(jpath, acc));
    var acc2 = kt_exec::PaperAccount { .. };
    assert(kt_store::load_paper_account_file(jpath, acc2));
    assert(acc2.cash_cents == acc.cash_cents && acc2.journal.len == 1 && acc2.journal[0].symbol[..] == "BTCUSDT");
    var csv: u8[>..] = [];
    kt_store::export_journal_csv(acc2, csv);
    assert(csv.len > 60);
}

fn test_p4_deribit_xbrl_and_yield_curve_parsers() {
    // 1. Deribit Option Instrument & Book Summary JSON parser + Unified Option Surface
    let exp_ms, st, is_c, ok = kt_data::parse_deribit_instrument_name("BTC-25DEC26-90000-C");
    assert(ok && exp_ms > 0 && abs(st - 90000.0) < 0.01 && is_c);
    let _, st2, is_c2, ok2 = kt_data::parse_deribit_instrument_name("ETH-5JUN26-3000-P");
    assert(ok2 && abs(st2 - 3000.0) < 0.01 && !is_c2);

    let deribit_j = "{\"result\":[{\"instrument_name\":\"BTC-25DEC26-80000-P\",\"underlying_price\":85000.0,\"mark_price\":0.032,\"mark_iv\":62.0,\"open_interest\":420.0},{\"instrument_name\":\"BTC-25DEC26-85000-C\",\"underlying_price\":85000.0,\"mark_price\":0.055,\"mark_iv\":56.0,\"open_interest\":380.0},{\"instrument_name\":\"BTC-25DEC26-90000-C\",\"underlying_price\":85000.0,\"mark_price\":0.030,\"mark_iv\":58.0,\"open_interest\":510.0}]}";
    var spot_out: f64 = 0.0;
    var cts: kt_options::OptionContract[>..] = [];
    assert(kt_data::parse_deribit_book_summary_json(deribit_j, spot_out, cts));
    assert(abs(spot_out - 85000.0) < 0.1 && cts.len == 3);
    var surf = kt_options::OptionSurfaceSummary { .. };
    var osrc: u8[>..] = [];
    kt_data::load_option_surface("BTCUSDT", 85000.0, 0.56, false, 1790000000000, surf, osrc);
    assert(osrc[..] == "BSM SYNTHETIC" && surf.rows.len == 11 && surf.max_pain > 0.0);

    // 2. SEC EDGAR XBRL companyfacts parser -> TTM Revenue/NI/FCF/PE/PS/FCF Yield
    let xbrl_j = "{\"facts\":{\"dei\":{\"EntityCommonStockSharesOutstanding\":{\"units\":{\"shares\":[{\"end\":\"2025-10-26\",\"val\":1000000000,\"form\":\"10-Q\"}]}}},\"us-gaap\":{\"Revenues\":{\"units\":{\"USD\":[{\"end\":\"2025-01-26\",\"val\":10000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q1\"},{\"end\":\"2025-04-27\",\"val\":11000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q2\"},{\"end\":\"2025-07-27\",\"val\":12000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q3\"},{\"end\":\"2025-10-26\",\"val\":13000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q4\"}]}},\"NetIncomeLoss\":{\"units\":{\"USD\":[{\"end\":\"2025-01-26\",\"val\":2000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q1\"},{\"end\":\"2025-04-27\",\"val\":2500000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q2\"},{\"end\":\"2025-07-27\",\"val\":2500000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q3\"},{\"end\":\"2025-10-26\",\"val\":3000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q4\"}]}},\"NetCashProvidedByUsedInOperatingActivities\":{\"units\":{\"USD\":[{\"end\":\"2025-01-26\",\"val\":3000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q1\"},{\"end\":\"2025-04-27\",\"val\":3000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q2\"},{\"end\":\"2025-07-27\",\"val\":3000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q3\"},{\"end\":\"2025-10-26\",\"val\":3000000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q4\"}]}},\"PaymentsToAcquirePropertyPlantAndEquipment\":{\"units\":{\"USD\":[{\"end\":\"2025-01-26\",\"val\":500000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q1\"},{\"end\":\"2025-04-27\",\"val\":500000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q2\"},{\"end\":\"2025-07-27\",\"val\":500000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q3\"},{\"end\":\"2025-10-26\",\"val\":500000000,\"form\":\"10-Q\",\"frame\":\"CY2025Q4\"}]}},\"CashAndCashEquivalentsAtCarryingValue\":{\"units\":{\"USD\":[{\"end\":\"2025-10-26\",\"val\":25000000000,\"form\":\"10-Q\"}]}},\"LongTermDebt\":{\"units\":{\"USD\":[{\"end\":\"2025-10-26\",\"val\":5000000000,\"form\":\"10-Q\"}]}}}}}";
    var fa = kt_data::FundamentalSnapshot { .. };
    assert(kt_data::parse_sec_companyfacts_json(xbrl_j, "NVDA", "0001045810", 200.0, fa));
    assert(fa.valid && fa.quarter_count == 4);
    assert(abs(fa.ttm_revenue_b - 46.0) < 0.01);
    assert(abs(fa.ttm_net_inc_b - 10.0) < 0.01);
    assert(abs(fa.ttm_fcf_b - 10.0) < 0.01);
    assert(abs(fa.pe_ratio - 20.0) < 0.01);
    assert(abs(fa.fcf_yield_pct - 5.0) < 0.01);
    assert(abs(fa.net_cash_b - 20.0) < 0.01);

    // 3. US Treasury Yield Curve Term Structure parser
    let yc_j = "{\"data\":[{\"record_date\":\"2026-11-30\",\"security_desc\":\"Treasury Bills\",\"avg_interest_rate_amt\":\"4.50\"},{\"record_date\":\"2026-11-30\",\"security_desc\":\"Treasury Notes\",\"avg_interest_rate_amt\":\"3.80\"},{\"record_date\":\"2026-11-30\",\"security_desc\":\"Treasury Bonds\",\"avg_interest_rate_amt\":\"4.10\"}]}";
    var yc = kt_data::YieldCurveSnapshot { .. };
    assert(kt_data::parse_treasury_curve_json(yc_j, yc));
    assert(yc.valid && yc.count == 3 && yc.regime[..] == "INVERTED");
    assert(abs(yc.spread_long_short_bps - (-40.0)) < 0.01);
}

fn test_p5_basket_defillama_and_portfolio_import() {
    // 1. 3-leg Weighted Basket routing inside load_bars_with_fallback
    var bbars: kt_model::OHLCV[>..] = [];
    var bsrc: u8[>..] = [];
    kt_data::load_bars_with_fallback("0.5*NVDA + 0.5*AMD - SPY", "1D", 120, false, bbars, bsrc);
    assert(bbars.len == 120 && bsrc[..] == "BASKET DEMO" && bbars[0].high >= bbars[0].low);

    // 2. DeFiLlama Stablecoin M2 & Chain TVL JSON parsers
    let st_j = "{\"peggedAssets\":[{\"symbol\":\"USDT\",\"circulating\":{\"peggedUSD\":140000000000}},{\"symbol\":\"USDC\",\"circulating\":{\"peggedUSD\":60000000000}}]}";
    var tb: f64 = 0.0; var td: f64 = 0.0; var cd: f64 = 0.0;
    assert(kt_data::parse_defillama_stablecoins_json(st_j, tb, td, cd));
    assert(abs(tb - 200.0) < 0.01 && abs(td - 70.0) < 0.01 && abs(cd - 30.0) < 0.01);
    let ch_j = "[{\"name\":\"Solana\",\"tvl\":12000000000},{\"name\":\"Ethereum\",\"tvl\":64000000000},{\"name\":\"Tron\",\"tvl\":8000000000}]";
    var tvl_b: f64 = 0.0; var tc: i64 = 0;
    var tops: kt_data::OnChainChainTvl[5] = [kt_data::OnChainChainTvl { .. }; 5];
    assert(kt_data::parse_defillama_chains_json(ch_j, tvl_b, tc, tops));
    assert(tc == 3 && abs(tvl_b - 84.0) < 0.01 && tops[0].name[..] == "Ethereum");

    // 3. Read-Only Holdings Importer (CSV & JSON) + Cross-Venue Carry
    let csv = "symbol,qty,avg_entry,market_px\nBTCUSDT,0.5,80000,84000\nNVDA,100,120,140\n";
    var hs: kt_data::ImportedHolding[>..] = [];
    assert(kt_data::parse_holdings_csv(csv, hs) && hs.len == 2);
    let tot_v, cw, ew, upnl = kt_data::summarize_imported_holdings(hs[..]);
    assert(abs(tot_v - 56000.0) < 0.1 && abs(cw - 0.75) < 0.01 && abs(ew - 0.25) < 0.01 && abs(upnl - 4000.0) < 0.1);

    let hj = "{\"holdings\":[{\"symbol\":\"ETHUSDT\",\"qty\":10,\"avgEntry\":2400,\"marketPx\":2500}]}";
    var hs2: kt_data::ImportedHolding[>..] = [];
    assert(kt_data::parse_holdings_json(hj, hs2) && hs2.len == 1 && hs2[0].symbol[..] == "ETHUSDT");

    var carry = kt_analytics::VenueCarryReport { .. };
    kt_data::load_cross_venue_carry("BTCUSDT", false, carry);
    assert(carry.binance_px > 0.0 && carry.cb_premium_bps > 0.0);
}
