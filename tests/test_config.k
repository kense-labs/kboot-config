import std;
import kboot_config from "..";

@kboot_config::Traced("async_traced_op")
async fn traced_async_add(a: i64, b: i64) -> i64 {
    await yield_now();
    return a + b;
}

@kboot_config::TracedSync("sync_traced_op")
fn traced_sync_add(a: i64, b: i64) -> i64 {
    return a + b;
}

@kboot_config::Timed("billing.compute_tax")
@kboot_config::AuditLog("billing.compute_tax")
async fn aop_compute_tax_async(cents: i64) -> i64 {
    await yield_now();
    return cents / 10;
}

@kboot_config::TimedSync("billing.fee")
@kboot_config::AuditLogSync("billing.fee")
fn aop_compute_fee_sync(cents: i64) -> i64 {
    return cents / 20;
}

struct DiTestCfg {
    dsn: u8[..63] = "postgres://prod",
    sender: u8[..63] = "noreply@kense.ai",
}

struct DiDb {
    dsn: u8[..63] = "",
    is_mock: bool = false,
}

struct DiMailer {
    sender: u8[..63] = "",
    ready: bool = false,
}

@kboot_config::ProvideSync("primary_db")
fn kboot_providers::make_db(cfg: const DiTestCfg&) -> DiDb {
    return DiDb { dsn: cfg.dsn, is_mock: false };
}

@kboot_config::Provide("mailer")
async fn kboot_providers::make_mailer(cfg: const DiTestCfg&) -> DiMailer {
    await yield_now();
    return DiMailer { sender: cfg.sender, ready: true };
}

@kboot_config::ProvideSync("mock_db")
fn kboot_providers::make_real_mock_db(cfg: const DiTestCfg&) -> DiDb {
    return DiDb { dsn: cfg.dsn, is_mock: false };
}

@kboot_config::Override("mock_db")
fn kboot_overrides::override_mock_db(cfg: const DiTestCfg&) -> DiDb {
    let _ = cfg;
    return DiDb { dsn: "sqlite::memory:", is_mock: true };
}

@kboot_config::Injectable("singleton")
struct kboot_services::OrderRepo {
    @kboot_config::Inject("primary_db") db: DiDb = DiDb { .. },
}

@kboot_config::Injectable("singleton")
struct kboot_services::OrderService {
    @kboot_config::Inject("primary_db") db: DiDb = DiDb { .. },
    @kboot_config::Inject("mailer") mailer: DiMailer = DiMailer { .. },
    @kboot_config::Inject("") repo: kboot_services::OrderRepo = kboot_services::OrderRepo { .. },
}

@kboot_config::Injectable("scoped")
struct kboot_services::TestOrderService {
    @kboot_config::Inject("mock_db") db: DiDb = DiDb { .. },
}

@kboot_config::ConfigProps("DB")
struct DbPropsTest {
    @kboot_config::ConfigRequired
    host: u8[..63] = "localhost",
    port: i32 = 5432,
    pool_max: i64 = 8,
    ssl: bool = false,
    @kboot_config::ConfigKey("CUSTOM_DB_NAME")
    database: u8[..63] = "app",
}

fn main() {
    var cfg = kboot_config::Config { .. };
    let sample = """
        # KBoot configuration
        APP_NAME=KSpace
        export PORT="8080"
        DEBUG=true # inline comment
        SECRET='my-secret-value'
        """;
    let n = kboot_config::config_load_dotenv_str(cfg, sample, true);
    assert(n == 4);

    var app: u8[>..] = [];
    kboot_config::config_get_override_first(cfg, "APP_NAME", "fallback", app);
    assert(app[..] == "KSpace");
    assert(kboot_config::config_get_int(cfg, "PORT", 3000) == 8080);
    assert(kboot_config::config_get_bool(cfg, "DEBUG", false) == true);

    var sec: u8[>..] = [];
    kboot_config::config_get_override_first(cfg, "SECRET", "", sec);
    assert(sec[..] == "my-secret-value");

    // Redaction test (case-insensitive Bearer/Basic, multi-space, Base64 chars, ksac_ OAuth code)
    let logger = kboot_config::Logger { component: "kspace", min_level: kboot_config::LOG_INFO, json_format: true };
    var line: u8[>..] = [];
    kboot_config::log_format(logger, kboot_config::LOG_INFO, "auth failed with bearer  tok+abc/def= and Basic dXNlcjpwYXNz and ksac_oauth123 and sk-live999", "trc_1", line);
    assert(find(line, "tok+abc") < 0);
    assert(find(line, "dXNlcjpwYXNz") < 0);
    assert(find(line, "ksac_oauth123") < 0);
    assert(find(line, "sk-live999") < 0);
    assert(find(line, "[REDACTED]") >= 0);
    assert(find(line, "\"trace_id\":\"trc_1\"") >= 0);

    // Plain-text log CRLF injection sanitization
    let plain_logger = kboot_config::Logger { component: "kspace", min_level: kboot_config::LOG_INFO, json_format: false };
    var plain_line: u8[>..] = [];
    kboot_config::log_format(plain_logger, kboot_config::LOG_INFO, "line1\r\n[ERROR] forged", "t\n1", plain_line);
    // Only the single trailing newline is allowed
    assert(find(plain_line[..plain_line.len - 1], "\n") < 0);
    assert(find(plain_line, "\r") < 0);

    // Metrics test
    var metrics = kboot_config::Metrics { .. };
    kboot_config::metric_inc(metrics, "http_requests_total", 1);
    kboot_config::metric_inc(metrics, "http_requests_total", 4);
    kboot_config::metric_set(metrics, "active_sse_streams", 12);
    assert(kboot_config::metric_get(metrics, "http_requests_total") == 5);
    var prom: u8[>..] = [];
    kboot_config::metrics_render_prometheus(metrics, prom);
    assert(find(prom, "http_requests_total 5") >= 0);
    assert(find(prom, "active_sse_streams 12") >= 0);

    // Enterprise fail-fast ConfigReport & Prometheus LatencyHistogram
    var rep = kboot_config::ConfigReport { .. };
    var out_v: u8[>..] = [];
    assert(!kboot_config::config_require(cfg, "KBOOT_MISSING_A", rep, out_v));
    assert(!kboot_config::config_require(cfg, "KBOOT_MISSING_B", rep, out_v));
    assert(!kboot_config::config_report_ok(rep) && rep.missing.len == 2);
    var rep_txt: u8[>..] = [];
    kboot_config::config_report_format(rep, rep_txt);
    assert(find(rep_txt, "KBOOT_MISSING_A") >= 0 && find(rep_txt, "KBOOT_MISSING_B") >= 0);

    var hist = kboot_config::LatencyHistogram { .. };
    kboot_config::hist_observe_us(hist, 80);
    kboot_config::hist_observe_us(hist, 600);
    kboot_config::hist_observe_us(hist, 12000);
    var hprom: u8[>..] = [];
    kboot_config::hist_render_prometheus(hist, "http_request_duration_us", hprom);
    assert(find(hprom, "http_request_duration_us_bucket{le=\"100\"} 1") >= 0);
    assert(find(hprom, "http_request_duration_us_bucket{le=\"+Inf\"} 3") >= 0);
    assert(find(hprom, "http_request_duration_us_count 3") >= 0);

    // Pass-2 regressions: .env empty-value inline comment, quoted/URL-encoded redaction, negative max_val & prom dedup
    var cfg2 = kboot_config::Config { .. };
    let _ = kboot_config::config_load_dotenv_str(cfg2, "JWT_SECRET= # set in prod\nexport\tAPP_ENV=prod\t# comment\n", true);
    var crep = kboot_config::ConfigReport { .. };
    var req_v: u8[>..] = [];
    assert(!kboot_config::config_require(cfg2, "JWT_SECRET", crep, req_v));
    assert(kboot_config::config_require(cfg2, "APP_ENV", crep, req_v) && req_v[..] == "prod");

    var red2: u8[>..] = [];
    kboot_config::redact_secrets("auth=Bearer \"top_secret_99\" url=sk-abc%2FSECRET task-123", red2);
    assert(find(red2, "top_secret_99") < 0 && find(red2, "SECRET") < 0 && find(red2, "task-123") >= 0);

    var m2 = kboot_config::Metrics { .. };
    kboot_config::metric_inc(m2, "http.req", 2);
    kboot_config::metric_inc(m2, "http-req", 3);
    assert(kboot_config::metric_get(m2, "http_req") == 5);
    kboot_config::metric_observe(m2, "temp_c", -10);
    kboot_config::metric_observe(m2, "temp_c", -4);
    var m2p: u8[>..] = [];
    kboot_config::metrics_render_prometheus(m2, m2p);
    assert(find(m2p, "temp_c_max -4") >= 0);

    // Pass-3 regressions: RFC 6750 '~' token char, URL-encoded %20 Bearer / %20sk- redaction, atomic trace duration
    var r_tilde: u8[>..] = [];
    kboot_config::redact_secrets("Authorization: Bearer abc~SECRET_TAIL_999", r_tilde);
    assert(find(r_tilde, "SECRET_TAIL") < 0);
    var r_pct: u8[>..] = [];
    kboot_config::redact_secrets("GET /cb?auth=Bearer%20secret_jwt_tok&k=%20sk-live999", r_pct);
    assert(find(r_pct, "secret_jwt_tok") < 0 && find(r_pct, "sk-live999") < 0);
    kboot_config::trace_record_span("test_span", clock_ns() - 5000);
    assert(kboot_config::trace_get_last_duration_us() >= 1);

    // Pass-4 regressions: URL-encoded %3D/%3A delimiter redaction, Bearer%20%20"secret", UTF-8 BOM + unclosed quotes, case-insensitive bool, counter monotonicity & atomic trace_logging_enabled
    var r_p4: u8[>..] = [];
    kboot_config::redact_secrets("next=%2Fapi%3Fkey%3Dsk-live-secret123 hdr=Authorization%3ABearer%20tok123 x=Bearer%20%20\"super_secret\"", r_p4);
    assert(find(r_p4, "sk-live-secret123") < 0 && find(r_p4, "tok123") < 0 && find(r_p4, "super_secret") < 0);
    var cfg4 = kboot_config::Config { .. };
    let _ = kboot_config::config_load_dotenv_str(cfg4, "\xEF\xBB\xBFPORT=8080\nTLS=ON\nPASS=\"unclosed\n", true);
    assert(kboot_config::config_get_int(cfg4, "PORT", 0) == 8080);
    assert(kboot_config::config_get_bool(cfg4, "TLS", false));
    var pass_v: u8[>..] = [];
    kboot_config::config_get(cfg4, "PASS", "", pass_v);
    assert(pass_v[..] == "\"unclosed");
    var m4 = kboot_config::Metrics { .. };
    kboot_config::metric_inc(m4, "req_cnt", 5);
    kboot_config::metric_inc(m4, "req_cnt", -10);
    assert(kboot_config::metric_get(m4, "req_cnt") == 5);
    kboot_config::trace_set_logging_enabled(false);
    assert(!kboot_config::trace_is_logging_enabled());

    // Wave-1 coverage: UTF-8 clipping, arena compaction, dotenv file + escapes + no-override,
    // config_get env/default, bool false/default, Basic%20 & escaped-quote redaction, log_emit WARN/ERROR,
    // metrics >16 keys hash probing + new summary, trace logging enabled
    var cfg_c = kboot_config::Config { .. };
    // UTF-8 3-byte char at boundary of clip127
    var long_utf8: u8[>..] = [];
    for _ in 126 { long_utf8.push('a'); }
    long_utf8.append("中"); // 3 bytes starting at 126 -> clipped cleanly to 126
    kboot_config::config_set(cfg_c, long_utf8[..], "v");
    // Trigger arena compaction (>8192 bytes dead arena space)
    var big_v: u8[>..] = [];
    for _ in 1024 { big_v.push('x'); }
    for _ in 12 { kboot_config::config_set(cfg_c, "BIG_KEY", big_v[..]); }
    var big_out: u8[>..] = [];
    kboot_config::config_get(cfg_c, "BIG_KEY", "", big_out);
    assert(big_out.len == 1024);
    var env_out: u8[>..] = [];
    kboot_config::config_get(cfg_c, "PATH", "fallback", env_out);
    assert(env_out.len > 0);
    var def_out: u8[>..] = [];
    kboot_config::config_get(cfg_c, "KBOOT_DEFINITELY_MISSING_XYZ_999", "defval", def_out);
    assert(def_out[..] == "defval");

    let env_path = "/tmp/kboot_cfg_w1_test.env";
    assert(write_file(env_path, "ESC=\"a\\nb\\rc\\td\\\"e\"\nEXISTING=newval\nB_NO=off\nB_BAD=maybe\n"));
    kboot_config::config_set(cfg_c, "EXISTING", "keepme");
    let loaded_ok = kboot_config::config_load_dotenv_file(cfg_c, env_path, false);
    assert(loaded_ok);
    assert(!kboot_config::config_load_dotenv_file(cfg_c, "/tmp/kboot_definitely_no_such_file_999.env", false));
    let _ = delete_file(env_path);
    var ex_v: u8[>..] = [];
    kboot_config::config_get(cfg_c, "EXISTING", "", ex_v);
    assert(ex_v[..] == "keepme");
    var esc_v: u8[>..] = [];
    kboot_config::config_get(cfg_c, "ESC", "", esc_v);
    assert(esc_v[..] == "a\nb\rc\td\"e");
    assert(!kboot_config::config_get_bool(cfg_c, "B_NO", true));
    assert(kboot_config::config_get_bool(cfg_c, "B_BAD", true));

    var red_w1: u8[>..] = [];
    kboot_config::redact_secrets("h=Basic%20dXNlcjpwYXNz json=Bearer \\\"jwt_secret_val\\\"", red_w1);
    assert(find(red_w1, "dXNlcjpwYXNz") < 0 && find(red_w1, "jwt_secret_val") < 0);

    let l_w = kboot_config::Logger { component: "cov", min_level: kboot_config::LOG_WARN, json_format: false };
    kboot_config::log_emit(l_w, kboot_config::LOG_INFO, "suppressed", "");
    kboot_config::log_emit(l_w, kboot_config::LOG_WARN, "warn-msg", "tr1");
    kboot_config::log_emit(l_w, kboot_config::LOG_ERROR, "err-msg", "tr2");
    var loc_json: u8[>..] = [];
    let l_loc = kboot_config::Logger { component: "loc", min_level: kboot_config::LOG_INFO, json_format: true };
    kboot_config::log_format_loc(l_loc, kboot_config::LOG_INFO, "callsite", "trc_loc", loc_json);
    assert(find(loc_json[..], "\"file\":\"test_config.k\"") >= 0 && find(loc_json[..], "\"line\":") >= 0);

    var m_w1 = kboot_config::Metrics { .. };
    for i in 24 {
        var kn: u8[>..] = [];
        format(kn, "metric_k_", i);
        kboot_config::metric_inc(m_w1, kn[..], 1);
    }
    kboot_config::metric_observe(m_w1, "brand_new_summary", 42);
    assert(kboot_config::metric_get(m_w1, "metric_k_23") == 1);

    kboot_config::trace_set_logging_enabled(true);
    kboot_config::trace_record_span("cov_logged_span", clock_ns() - 2000);
    kboot_config::trace_set_logging_enabled(false);

    // Pass-5 regression: sat_add_i64 negative underflow saturation on gauge
    var m_p5 = kboot_config::Metrics { .. };
    kboot_config::metric_set(m_p5, "g_min", kboot_config::CFG_I64_MIN + 5);
    kboot_config::metric_inc(m_p5, "g_min", -100);
    assert(kboot_config::metric_get(m_p5, "g_min") == kboot_config::CFG_I64_MIN);

    // Fluent UFCS Config, ConfigReport, Metrics, LatencyHistogram & Logger chaining
    var fc = kboot_config::Config { .. };
    fc.set("APP_PORT", "9090")
      .load_dotenv("FEATURE_X=true\n", true);
    assert(!fc.load_dotenv_file("/nonexistent/.env.missing"));
    var fv: u8[>..] = [];
    fc.get("APP_PORT", "8000", fv);
    assert(fv[..] == "9090" && fc.get_int("APP_PORT", 8000) == 9090 && fc.get_bool("FEATURE_X", false));
    fv.clear();
    fc.get_override_first("APP_PORT", "8000", fv);
    assert(fv[..] == "9090");
    var frep = kboot_config::ConfigReport { .. };
    assert(!fc.require("MISSING_FLUENT_KEY", frep, fv) && !frep.ok());
    var fmsg: u8[>..] = [];
    frep.format_missing(fmsg);
    assert(find(fmsg, "MISSING_FLUENT_KEY") >= 0);

    var fm = kboot_config::Metrics { .. };
    fm.inc("req_total", 2).set("active_conns", 5).observe("lat_us", 120);
    assert(fm.get("req_total") == 2 && fm.get("active_conns") == 5);
    var fprom: u8[>..] = [];
    fm.render_prometheus(fprom);
    assert(find(fprom, "req_total 2") >= 0);

    var fh = kboot_config::LatencyHistogram { .. };
    fh.observe_us(50).observe_us(400);
    var fh_out: u8[>..] = [];
    fh.render_prometheus("http_lat", fh_out);
    assert(find(fh_out, "http_lat_count 2") >= 0);

    let flog = kboot_config::Logger { component: "fluent", min_level: kboot_config::LOG_ERROR + 10, json_format: true };
    flog.debug("d"); flog.info("i"); flog.warn("w"); flog.error("e");

    // Kense OS OTLP span JSON, DB pool Prometheus export & secret-redacted diagnostics snapshot
    let span = kboot_config::OtlpSpan {
        trace_id: "4bf92f3577b34da6a3ce929d0e0e4736",
        span_id: "00f067aa0ba902b7",
        parent_span_id: "1122334455667788",
        name: "POST /v1/repos",
        service: "khub",
        start_ns: 1000,
        end_ns: 2500,
        status_code: 1,
        attr_key: "kense.project",
        attr_val: "orgA/app",
    };
    var otlp: u8[>..] = [];
    kboot_config::otlp_span_format_json(span, otlp);
    assert(find(otlp, "\"resourceSpans\"") >= 0 && find(otlp, "\"service.name\"") >= 0 && find(otlp, "orgA/app") >= 0);

    var pbuf: u8[>..] = [];
    kboot_config::metrics_append_pool_prometheus(2, 6, 42, 40, 1, 3, pbuf);
    assert(find(pbuf, "kboot_db_pool_active_connections 2") >= 0 && find(pbuf, "kboot_db_pool_stale_releases_rejected_total 3") >= 0);

    fc.set("JWT_SECRET", "top-secret-xyz").set("APP_ENV", "prod");
    var diag: u8[>..] = [];
    kboot_config::diagnostics_snapshot_json("khub", "1.0.0", fc, fm, diag);
    assert(find(diag, "\"[REDACTED]\"") >= 0 && find(diag, "top-secret-xyz") < 0 && find(diag, "\"prod\"") >= 0);

    // Dynamic Runtime Log Level + Request-Scoped MDC JSON Logging + OTLP Batcher
    let mdc = kboot_config::MdcContext {
        trace_id: "4bf92f3577b34da6a3ce929d0e0e4736",
        span_id: "00f067aa0ba902b7",
        org_id: "orgA",
        project_id: "hub",
        request_id: "req_1",
        actor_id: "alice",
    };
    let ml = kboot_config::Logger { component: "api", min_level: kboot_config::LOG_INFO, json_format: true };
    var mline: u8[>..] = [];
    assert(!kboot_config::log_mdc_format_json(ml, kboot_config::LOG_DEBUG, mdc, "dbg", "", "", mline));
    kboot_config::log_set_runtime_level(kboot_config::LOG_DEBUG);
    assert(kboot_config::log_get_runtime_level() == kboot_config::LOG_DEBUG);
    assert(kboot_config::log_mdc_format_json(ml, kboot_config::LOG_DEBUG, mdc, "dbg", "api_token", "secret123", mline));
    assert(find(mline[..], "\"org_id\":\"orgA\"") >= 0 && find(mline[..], "\"[REDACTED]\"") >= 0 && find(mline[..], "secret123") < 0);
    kboot_config::log_set_runtime_level(-1);

    var ob = kboot_config::OtlpBatcher { service: "khub", max_batch: 2, .. };
    assert(kboot_config::otlp_batch_add(ob, span));
    assert(kboot_config::otlp_batch_add(ob, span));
    assert(!kboot_config::otlp_batch_add(ob, span) && ob.dropped == 1);
    var ob_json: u8[>..] = [];
    assert(kboot_config::otlp_batch_render_json(ob, ob_json) == 2 && find(ob_json[..], "\"resourceSpans\"") >= 0);
    kboot_config::otlp_batch_clear(ob);
    assert(ob.spans.len == 0);

    // P2: LatencyHist + Prometheus buckets + KMQ Lag Alert Evaluator
    var lh = kboot_config::LatencyHist { name: "api_dur_us", .. };
    kboot_config::hist_observe_us(lh, 500);
    kboot_config::hist_observe_us(lh, 4000);
    kboot_config::hist_observe_us(lh, 18000);
    assert(lh.count == 3 && kboot_config::hist_quantile_upper_us(lh, 95) == 20000);
    var hprom: u8[>..] = [];
    kboot_config::hist_render_prometheus(lh, hprom);
    assert(find(hprom[..], "api_dur_us_bucket{le=\"+Inf\"} 3") >= 0);
    var alrt: u8[>..] = [];
    assert(!kboot_config::obs_check_lag_alert("kmeter", "khub.events", 105, 100, 10, alrt));
    assert(kboot_config::obs_check_lag_alert("kmeter", "khub.events", 125, 100, 10, alrt) && find(alrt[..], "\"lag\":25") >= 0);

    // Async-first @Traced + sync @TracedSync decorators
    let t_before = kboot_config::trace_get_call_count();
    assert(traced_async_add(20, 22).join() == 42);
    assert(traced_sync_add(10, 5) == 15);
    assert(kboot_config::trace_get_call_count() == t_before + 2);

    // Compile-time `@ConfigProps` typed binding, profiles & W3C Trace Context (`traceparent`)
    var pcfg = kboot_config::Config { .. };
    pcfg.set("DB_HOST", "pg.internal")
        .set("DB_PORT", "5433")
        .set("DB_POOL_MAX", "32")
        .set("DB_SSL", "true")
        .set("CUSTOM_DB_NAME", "kense_prod")
        .set("KBOOT_PROFILE", "prod");
    assert(kboot_config::config_is_profile(pcfg, "prod"));
    var dprops = DbPropsTest { .. };
    var prep = kboot_config::ConfigReport { .. };
    assert(pcfg.bind_props(prep, dprops) && prep.ok());
    assert(dprops.host[..] == "pg.internal" && dprops.port == 5433 && dprops.pool_max == 32 && dprops.ssl && dprops.database[..] == "kense_prod");

    // Missing `@ConfigRequired` field fails fast into ConfigReport
    var bad_cfg = kboot_config::Config { .. };
    var bad_props = DbPropsTest { .. };
    var bad_rep = kboot_config::ConfigReport { .. };
    assert(!bad_cfg.bind_props(bad_rep, bad_props) && !bad_rep.ok());

    // W3C Trace Context Level 1 (`traceparent`) parsing, rejection of invalid IDs, and child span creation
    let valid_tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    var tc = kboot_config::TraceContext { .. };
    assert(kboot_config::w3c_parse_traceparent(valid_tp, tc));
    assert(tc.trace_id[..] == "4bf92f3577b34da6a3ce929d0e0e4736" && tc.span_id[..] == "00f067aa0ba902b7" && tc.sampled);
    assert(!kboot_config::w3c_parse_traceparent("00-00000000000000000000000000000000-00f067aa0ba902b7-01", tc));
    assert(!kboot_config::w3c_parse_traceparent("ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", tc));
    let child_tc = kboot_config::w3c_child_context(valid_tp);
    assert(child_tc.trace_id[..] == tc.trace_id[..] && child_tc.parent_span_id[..] == tc.span_id[..] && child_tc.span_id[..] != tc.span_id[..]);
    var tp_out: u8[>..] = [];
    kboot_config::w3c_format_traceparent(child_tc, tp_out);
    assert(tp_out.len == 55 && starts_with(tp_out[..], "00-4bf92f3577b34da6a3ce929d0e0e4736-"));

    // RAII `SpanGuard` (`using var sp = span_start(...)`) + OTLP batch recording
    var sg_batch = kboot_config::OtlpBatcher { service: "orders-api", max_batch: 8, .. };
    let calls_before = kboot_config::trace_get_call_count();
    {
        using var sp = kboot_config::span_start("orders-api", "POST /v1/orders", child_tc, "order.id", "ord_1");
        assert(!sp.finished && sp.span.status_code == 1);
        assert(kboot_config::span_finish_into(sp, sg_batch));
        assert(sp.finished && sp.span.end_ns >= sp.span.start_ns);
    }
    {
        using var sp_err = kboot_config::span_start("orders-api", "GET /v1/fail", child_tc);
        kboot_config::span_mark_error(sp_err, "upstream timeout");
        assert(sp_err.span.status_code == 2 && sp_err.span.attr_val[..] == "upstream timeout");
    }
    assert(kboot_config::trace_get_call_count() == calls_before + 2);
    var sg_json: u8[>..] = [];
    assert(kboot_config::otlp_batch_render_json(sg_batch, sg_json) == 1);
    assert(find(sg_json[..], "\"POST /v1/orders\"") >= 0 && find(sg_json[..], child_tc.trace_id[..]) >= 0);

    // Deterministic Feature Flags, Progressive Rollout, Allowlist & Kill-Switch
    var ffs = kboot_config::FeatureFlagSet { .. };
    assert(!kboot_config::flag_is_enabled(ffs, "missing.flag", "user_1"));
    assert(kboot_config::flag_set(ffs, "billing.v2", true, 25, "org_vip,org_canary"));
    assert(ffs.generation == 1);
    // Allowlisted tenants always enabled regardless of rollout bucket
    assert(kboot_config::flag_is_enabled(ffs, "billing.v2", "org_vip"));
    assert(kboot_config::flag_is_enabled(ffs, "billing.v2", "org_canary"));
    // Bucket determinism: same (flag, subject) always yields identical bucket in 0..99
    let b1 = kboot_config::flag_rollout_bucket("billing.v2", "user_42");
    let b2 = kboot_config::flag_rollout_bucket("billing.v2", "user_42");
    assert(b1 == b2 && b1 >= 0 && b1 < 100);
    // Monotonicity across 200 subjects: 25% rollout enables strictly between 10 and 90 subjects
    var hits25: i32 = 0;
    for idx in 0..200 {
        var sid: u8[>..] = [];
        format(sid, "u_", idx);
        if kboot_config::flag_is_enabled(ffs, "billing.v2", sid[..]) { hits25 += 1; }
    }
    assert(hits25 > 10 && hits25 < 90);
    // Emergency kill-switch overrides even allowlisted tenants!
    assert(kboot_config::flag_kill(ffs, "billing.v2", true));
    assert(!kboot_config::flag_is_enabled(ffs, "billing.v2", "org_vip"));
    // Load from Config (`FLAG_*`)
    var fcfg = kboot_config::Config { .. };
    fcfg.set("FLAG_SEARCH_V2", "on");
    fcfg.set("FLAG_PAYMENTS_KILL", "kill");
    fcfg.set("FLAG_AI_BETA", "50");
    assert(kboot_config::flag_load_from_config(ffs, fcfg) == 3);
    assert(kboot_config::flag_is_enabled(ffs, "SEARCH_V2", "anyone"));
    assert(!kboot_config::flag_is_enabled(ffs, "PAYMENTS_KILL", "anyone"));

    // Compile-Time AOP (`@Timed` / `@TimedSync` + `@AuditLog` / `@AuditLogSync`)
    kboot_config::aop_reset_stats();
    assert(aop_compute_tax_async(1000).join() == 100);
    assert(aop_compute_fee_sync(1000) == 50);
    assert(kboot_config::aop_timed_count() == 2 && kboot_config::aop_timed_last_ns() > 0 && kboot_config::aop_timed_total_ns() >= kboot_config::aop_timed_last_ns());
    assert(kboot_config::aop_audit_count() == 2);

    // Compile-Time Zero-Reflection `@Injectable` DI (Async + Sync + @Override + Cycle Detection + Introspection)
    {
        let dcfg = DiTestCfg { .. };
        using var di = kboot_config::di_session_open();
        let svc, ok = kboot_config::di_resolve<kboot_services::OrderService>(dcfg, di).join();
        assert(ok);
        assert(svc.db.dsn[..] == "postgres://prod" && !svc.db.is_mock);
        assert(svc.mailer.ready && svc.mailer.sender[..] == "noreply@kense.ai");
        assert(svc.repo.db.dsn[..] == "postgres://prod");
        var st: i32 = -1; var res: i64 = 0; var ovr: i64 = 0; var md: i64 = 0;
        kboot_config::di_session_stats(di, st, res, ovr, md);
        assert(st == kboot_config::DI_OK && res == 4 && ovr == 0 && md == 2);

        // `@Override` mock takes strict precedence over production `@ProvideSync`
        using var di_mock = kboot_config::di_session_open();
        let msvc, mok = kboot_config::di_resolve_sync<kboot_services::TestOrderService>(dcfg, di_mock);
        assert(mok && msvc.db.is_mock && msvc.db.dsn[..] == "sqlite::memory:");
        kboot_config::di_session_stats(di_mock, st, res, ovr, md);
        assert(st == kboot_config::DI_OK && ovr == 1);

        // One-line `di_wire` convenience wrapper
        let svc2, ok2 = kboot_config::di_wire<kboot_services::OrderService>(dcfg).join();
        assert(ok2 && svc2.repo.db.dsn[..] == "postgres://prod");

        // Active-stack cycle detection (`A -> B -> A` returns DI_ERR_CYCLE immediately!)
        using var di_cyc = kboot_config::di_session_open();
        assert(kboot_config::di_push_key(di_cyc, "svc_a") == kboot_config::DI_OK);
        assert(kboot_config::di_push_key(di_cyc, "svc_b") == kboot_config::DI_OK);
        assert(kboot_config::di_push_key(di_cyc, "svc_a") == kboot_config::DI_ERR_CYCLE);
        kboot_config::di_pop_key(di_cyc);
        kboot_config::di_pop_key(di_cyc);
        // Once popped, resolving `svc_a` cleanly succeeds again!
        assert(kboot_config::di_push_key(di_cyc, "svc_a") == kboot_config::DI_OK);
        kboot_config::di_pop_key(di_cyc);

        // Compile-time graph introspection JSON
        var graph_json: u8[>..] = [];
        let gcnt = kboot_config::di_describe_graph_json(graph_json);
        assert(gcnt >= 6);
        assert(find(graph_json[..], "OrderService") >= 0);
        assert(find(graph_json[..], "\"token\":\"primary_db\"") >= 0);
        assert(find(graph_json[..], "\"token\":\"mock_db\"") >= 0);
    }

    print("kboot_config tests passed");
}
