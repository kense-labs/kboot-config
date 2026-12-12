import std;
import kboot_config from "..";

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

    // Redaction test
    let logger = kboot_config::Logger { component: "kspace", min_level: kboot_config::LOG_INFO, json_format: true };
    var line: u8[>..] = [];
    kboot_config::log_format(logger, kboot_config::LOG_INFO, "auth failed with Bearer tok_secret123 and sk-live999", "trc_1", line);
    assert(find(line, "tok_secret123") < 0);
    assert(find(line, "sk-live999") < 0);
    assert(find(line, "[REDACTED]") >= 0);
    assert(find(line, "\"trace_id\":\"trc_1\"") >= 0);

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
    print("kboot_config tests passed");
}
