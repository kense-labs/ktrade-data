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
