// KBoot Config & Observability — Layered configuration (.env + env + defaults),
// structured JSON logger with credential redaction, and Prometheus/JSON metrics.

namespace kboot_config;

import std;
import os;
import json;

// ---------------------------------------------------------------------------
// Layered Configuration (.env + OS env + programmatic overrides + defaults)
// ---------------------------------------------------------------------------

struct ConfigEntry {
    key: u8[..127] = "",
    val_off: i64 = 0,
    val_len: i64 = 0,
}

root struct Config {
    entries: ConfigEntry[>..<] = [],
    arena: u8[>..] = [],
    index: i64[>..<] = [],
}

fn clip127(s: const u8[:]) -> const u8[:] {
    return if s.len > 127 { s[..127] } else { s };
}

fn config_reindex(cfg: Config&, new_cap: i64) {
    cfg.index.clear();
    cfg.index.resize(new_cap, 0);
    let mask = new_cap - 1;
    for i in cfg.entries.len {
        var slot = (hash(cfg.entries[i].key[..]) & (mask as u64)) as i64;
        while cfg.index[slot] != 0 {
            slot = (slot + 1) & mask;
        }
        cfg.index[slot] = i + 1;
    }
}

fn config_find_idx(cfg: const Config&, key: const u8[:]) -> i64 {
    if cfg.index.len == 0 {
        for i in cfg.entries.len {
            if cfg.entries[i].key[..] == key { return i; }
        }
        return -1;
    }
    let mask = cfg.index.len - 1;
    var slot = (hash(key) & (mask as u64)) as i64;
    loop {
        let v = cfg.index[slot];
        if v == 0 { return -1; }
        let idx = v - 1;
        if cfg.entries[idx].key[..] == key { return idx; }
        slot = (slot + 1) & mask;
    }
}

fn config_set(cfg: Config&, key: const u8[:], value: const u8[:]) {
    let k = clip127(trim(key));
    if k.len == 0 { return; }
    let off = cfg.arena.len;
    cfg.arena.append(value);
    let existing = config_find_idx(cfg, k);
    if existing >= 0 {
        cfg.entries[existing].val_off = off;
        cfg.entries[existing].val_len = value.len;
        return;
    }
    let new_idx = cfg.entries.len;
    cfg.entries.push(ConfigEntry { key: k, val_off: off, val_len: value.len });
    if cfg.index.len == 0 {
        config_reindex(cfg, 16);
    } else if (cfg.entries.len * 3) >= (cfg.index.len * 2) {
        config_reindex(cfg, cfg.index.len * 2);
    } else {
        let mask = cfg.index.len - 1;
        var slot = (hash(k) & (mask as u64)) as i64;
        while cfg.index[slot] != 0 {
            slot = (slot + 1) & mask;
        }
        cfg.index[slot] = new_idx + 1;
    }
}

fn config_lookup_local(cfg: const Config&, key: const u8[:], out: u8[>..]&) -> bool {
    let idx = config_find_idx(cfg, key);
    if idx < 0 { return false; }
    let e = cfg.entries[idx];
    out.append(cfg.arena[e.val_off..e.val_off + e.val_len]);
    return true;
}

// Parse .env text: supports comments (#), `export KEY=VAL`, single & double quotes.
// If `override_existing` is false, keys already set in Config or OS env are preserved.
fn config_load_dotenv_str(cfg: Config&, text: const u8[:], override_existing: bool) -> i64 {
    var loaded: i64 = 0;
    var pos: i64 = 0;
    while pos < text.len {
        let nl = find(text[pos..], "\n");
        let end = if nl < 0 { text.len } else { pos + nl };
        var line = trim(text[pos..end]);
        pos = if nl < 0 { text.len } else { end + 1 };
        if line.len == 0 || line[0] == '#' { continue; }
        if starts_with(line, "export ") {
            line = trim(line[7..]);
        }
        let eq = find(line, "=");
        if eq <= 0 { continue; }
        let key = trim(line[..eq]);
        var raw_val = trim(line[eq + 1..]);
        var unquoted: u8[>..] = [];
        if raw_val.len >= 2 && raw_val[0] == '"' && raw_val[raw_val.len - 1] == '"' {
            let inner = raw_val[1..raw_val.len - 1];
            var i: i64 = 0;
            while i < inner.len {
                if inner[i] == '\\' && i + 1 < inner.len {
                    let nx = inner[i + 1];
                    if nx == 'n' { unquoted.push('\n'); }
                    else if nx == 'r' { unquoted.push('\r'); }
                    else if nx == 't' { unquoted.push('\t'); }
                    else { unquoted.push(nx); }
                    i += 2;
                    continue;
                }
                unquoted.push(inner[i]);
                i += 1;
            }
        } else if raw_val.len >= 2 && raw_val[0] == '\'' && raw_val[raw_val.len - 1] == '\'' {
            unquoted.append(raw_val[1..raw_val.len - 1]);
        } else {
            // Strip unquoted trailing inline comment ` # ...`
            let hash = find(raw_val, " #");
            if hash >= 0 { raw_val = trim(raw_val[..hash]); }
            unquoted.append(raw_val);
        }
        if !override_existing {
            var tmp: u8[>..] = [];
            if config_lookup_local(cfg, key, tmp) || env(key, tmp) {
                continue;
            }
        }
        config_set(cfg, key, unquoted[..]);
        loaded += 1;
    }
    return loaded;
}

fn config_load_dotenv_file(cfg: Config&, path: const u8[:], override_existing: bool) -> bool {
    var content: u8[>..] = [];
    if !read_file(path, content) { return false; }
    let _ = config_load_dotenv_str(cfg, content[..], override_existing);
    return true;
}

// Resolution priority: OS environment variable -> Config (.env / overrides) -> default_val.
fn config_get(cfg: const Config&, key: const u8[:], default_val: const u8[:], out: u8[>..]&) {
    if env(key, out) { return; }
    if config_lookup_local(cfg, key, out) { return; }
    out.append(default_val);
}

// Priority when programmatic override beats OS env (useful for tests & layered configs).
fn config_get_override_first(cfg: const Config&, key: const u8[:], default_val: const u8[:], out: u8[>..]&) {
    if config_lookup_local(cfg, key, out) { return; }
    if env(key, out) { return; }
    out.append(default_val);
}

fn config_get_int(cfg: const Config&, key: const u8[:], default_val: i64) -> i64 {
    var buf: u8[>..] = [];
    config_get(cfg, key, "", buf);
    if buf.len == 0 { return default_val; }
    let v, ok = parse_int(trim(buf[..]), 10);
    return if ok { v } else { default_val };
}

fn config_get_bool(cfg: const Config&, key: const u8[:], default_val: bool) -> bool {
    var buf: u8[>..] = [];
    config_get(cfg, key, "", buf);
    let s = trim(buf[..]);
    if s.len == 0 { return default_val; }
    if s == "1" || s == "true" || s == "TRUE" || s == "yes" || s == "YES" || s == "on" { return true; }
    if s == "0" || s == "false" || s == "FALSE" || s == "no" || s == "NO" || s == "off" { return false; }
    return default_val;
}

// Enterprise Fail-Fast Boot Config Validation (collects all missing required env vars before aborting).
root struct ConfigReport {
    missing: u8[..63][>..<] = [],
}

fn config_require(cfg: const Config&, key: const u8[:], report: ConfigReport&, out: u8[>..]&) -> bool {
    let start = out.len;
    config_get(cfg, key, "", out);
    if trim(out[start..]).len == 0 {
        out.resize(start);
        report.missing.push(if key.len <= 63 { key } else { key[..63] });
        return false;
    }
    return true;
}

fn config_report_ok(report: const ConfigReport&) -> bool {
    return report.missing.len == 0;
}

fn config_report_format(report: const ConfigReport&, out: u8[>..]&) {
    if report.missing.len == 0 { return; }
    out.append("missing required configuration keys: ");
    for i in report.missing.len {
        if i > 0 { out.append(", "); }
        out.append(report.missing[i][..]);
    }
}

// ---------------------------------------------------------------------------
// Secret Redaction & Structured JSON Logger
// ---------------------------------------------------------------------------

let LOG_DEBUG: i32 = 10;
let LOG_INFO: i32 = 20;
let LOG_WARN: i32 = 30;
let LOG_ERROR: i32 = 40;

fn is_token_char(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.';
}

// Mask common credential prefixes (sk-, ks_, oa_, ghp_, Bearer , JWT eyJ) in log strings.
// Fast-path: scans in bulk and copies unchanged input in a single append when clean.
fn redact_secrets(input: const u8[:], out: u8[>..]&) {
    var i: i64 = 0;
    var clean_start: i64 = 0;
    while i < input.len {
        let c = input[i];
        var matched_prefix: i64 = 0;
        var is_bearer = false;
        if c == 'B' && i + 7 <= input.len && input[i..i + 7] == "Bearer " {
            matched_prefix = 7;
            is_bearer = true;
        } else if c == 's' && i + 3 <= input.len && input[i + 1] == 'k' && input[i + 2] == '-' {
            matched_prefix = 3;
        } else if c == 'k' && i + 3 <= input.len && input[i + 1] == 's' && input[i + 2] == '_' {
            matched_prefix = 3;
        } else if c == 'o' && i + 3 <= input.len && input[i + 1] == 'a' && input[i + 2] == '_' {
            matched_prefix = 3;
        } else if c == 'g' && i + 4 <= input.len && input[i..i + 4] == "ghp_" {
            matched_prefix = 4;
        } else if c == 'e' && i + 20 <= input.len && input[i + 1] == 'y' && input[i + 2] == 'J' {
            matched_prefix = 3;
        }

        if matched_prefix > 0 {
            if i > clean_start {
                out.append(input[clean_start..i]);
            }
            if is_bearer {
                out.append("Bearer [REDACTED]");
            } else {
                out.append("[REDACTED]");
            }
            i += matched_prefix;
            while i < input.len && is_token_char(input[i]) {
                i += 1;
            }
            clean_start = i;
            continue;
        }
        i += 1;
    }
    if clean_start < input.len {
        out.append(input[clean_start..]);
    }
}

struct Logger {
    component: u8[..63] = "kboot",
    min_level: i32 = 20,
    json_format: bool = true,
}

fn level_name(lvl: i32) -> const u8[:] {
    if lvl <= LOG_DEBUG { return "DEBUG"; }
    if lvl <= LOG_INFO { return "INFO"; }
    if lvl <= LOG_WARN { return "WARN"; }
    return "ERROR";
}

fn log_format(l: const Logger&, level: i32, msg: const u8[:], trace_id: const u8[:], out: u8[>..]&) {
    var safe_msg: u8[>..] = [];
    redact_secrets(msg, safe_msg);
    let ts_ms = time_ns() / 1000000;
    if l.json_format {
        out.append("{\"ts\":");
        json::format_int(out, ts_ms);
        out.append(",\"level\":");
        json::format_string(out, level_name(level));
        out.append(",\"component\":");
        json::format_string(out, l.component[..]);
        if trace_id.len > 0 {
            out.append(",\"trace_id\":");
            json::format_string(out, trace_id);
        }
        out.append(",\"msg\":");
        json::format_string(out, safe_msg[..]);
        out.append("}\n");
    } else {
        format(out, "[", level_name(level), "] ", l.component[..]);
        if trace_id.len > 0 { format(out, " trace=", trace_id); }
        format(out, " ", safe_msg[..], "\n");
    }
}

fn log_emit(l: const Logger&, level: i32, msg: const u8[:], trace_id: const u8[:]) {
    if level < l.min_level { return; }
    var line: u8[>..] = [];
    log_format(l, level, msg, trace_id, line);
    write_stderr(line[..]);
}

// ---------------------------------------------------------------------------
// Metrics Registry (O(1) Hash-Indexed Counters, Gauges & Latency Summaries)
// ---------------------------------------------------------------------------

struct MetricPoint {
    name: u8[..63] = "",
    kind: u8[..15] = "counter",
    value: i64 = 0,
    count: i64 = 0,
    max_val: i64 = 0,
}

root struct Metrics {
    points: MetricPoint[>..<] = [],
    index: i64[>..<] = [],
}

fn metrics_reindex(m: Metrics&, new_cap: i64) {
    m.index.clear();
    m.index.resize(new_cap, 0);
    let mask = new_cap - 1;
    for i in m.points.len {
        var slot = (hash(m.points[i].name[..]) & (mask as u64)) as i64;
        while m.index[slot] != 0 {
            slot = (slot + 1) & mask;
        }
        m.index[slot] = i + 1;
    }
}

fn metrics_find_idx(m: const Metrics&, name: const u8[:]) -> i64 {
    if m.index.len == 0 {
        for i in m.points.len {
            if m.points[i].name[..] == name { return i; }
        }
        return -1;
    }
    let mask = m.index.len - 1;
    var slot = (hash(name) & (mask as u64)) as i64;
    loop {
        let v = m.index[slot];
        if v == 0 { return -1; }
        let idx = v - 1;
        if m.points[idx].name[..] == name { return idx; }
        slot = (slot + 1) & mask;
    }
}

fn metrics_ensure_idx(m: Metrics&, k: const u8[:], kind: const u8[:]) -> i64 {
    let existing = metrics_find_idx(m, k);
    if existing >= 0 { return existing; }
    let idx = m.points.len;
    m.points.push(MetricPoint { name: k, kind: kind, value: 0, count: 0, max_val: 0 });
    if m.index.len == 0 {
        metrics_reindex(m, 32);
    } else if (m.points.len * 3) >= (m.index.len * 2) {
        metrics_reindex(m, m.index.len * 2);
    } else {
        let mask = m.index.len - 1;
        var slot = (hash(k) & (mask as u64)) as i64;
        while m.index[slot] != 0 {
            slot = (slot + 1) & mask;
        }
        m.index[slot] = idx + 1;
    }
    return idx;
}

fn metric_inc(m: Metrics&, name: const u8[:], delta: i64) {
    let k = if name.len > 63 { name[..63] } else { name };
    let idx = metrics_ensure_idx(m, k, "counter");
    m.points[idx].value += delta;
}

fn metric_set(m: Metrics&, name: const u8[:], val: i64) {
    let k = if name.len > 63 { name[..63] } else { name };
    let idx = metrics_ensure_idx(m, k, "gauge");
    m.points[idx].value = val;
    m.points[idx].kind = "gauge";
}

// Observe a latency/size sample (e.g. microseconds) into a Prometheus summary metric.
fn metric_observe(m: Metrics&, name: const u8[:], sample: i64) {
    let k = if name.len > 63 { name[..63] } else { name };
    let idx = metrics_ensure_idx(m, k, "summary");
    m.points[idx].kind = "summary";
    m.points[idx].value += sample;
    m.points[idx].count += 1;
    if sample > m.points[idx].max_val {
        m.points[idx].max_val = sample;
    }
}

fn metric_get(m: const Metrics&, name: const u8[:]) -> i64 {
    let idx = metrics_find_idx(m, name);
    return if idx >= 0 { m.points[idx].value } else { 0 };
}

fn metrics_render_prometheus(m: const Metrics&, out: u8[>..]&) {
    for i in m.points.len {
        let p = m.points[i];
        if p.kind[..] == "summary" {
            format(out, "# TYPE ", p.name[..], " summary\n");
            format(out, p.name[..], "_sum ", p.value, "\n");
            format(out, p.name[..], "_count ", p.count, "\n");
            format(out, p.name[..], "_max ", p.max_val, "\n");
        } else {
            format(out, "# TYPE ", p.name[..], " ", p.kind[..], "\n");
            format(out, p.name[..], " ", p.value, "\n");
        }
    }
}

// Enterprise Prometheus Latency Histogram (microsecond buckets: 100, 500, 1000, 5000, 25000, 100000, 500000, +Inf)
let HIST_BOUNDS_US: i64[7] = [100, 500, 1000, 5000, 25000, 100000, 500000];

struct LatencyHistogram {
    buckets: i64[8] = [0; 8],
    sum_us: i64 = 0,
    count: i64 = 0,
}

fn hist_observe_us(h: LatencyHistogram&, us: i64) {
    let v = if us > 0 { us } else { 0 };
    h.sum_us += v;
    h.count += 1;
    for i in 7 {
        if v <= HIST_BOUNDS_US[i] { h.buckets[i] += 1; }
    }
    h.buckets[7] += 1;
}

fn hist_render_prometheus(h: const LatencyHistogram&, name: const u8[:], out: u8[>..]&) {
    format(out, "# TYPE ", name, " histogram\n");
    for i in 7 {
        format(out, name, "_bucket{le=\"", HIST_BOUNDS_US[i], "\"} ", h.buckets[i], "\n");
    }
    format(out, name, "_bucket{le=\"+Inf\"} ", h.buckets[7], "\n");
    format(out, name, "_sum ", h.sum_us, "\n");
    format(out, name, "_count ", h.count, "\n");
}

// ---------------------------------------------------------------------------
// Compile-Time AOP Tracing Wrapper Decorators (`wrap { next() }` / `await next()`)
// ---------------------------------------------------------------------------

var trace_logging_enabled: bool = false;
var trace_call_count: i64 = 0;
var trace_last_duration_us: i64 = 0;

fn trace_record_span(label: const u8[:], start_ns: i64) {
    let dt_us = (time_ns() - start_ns) / 1000;
    trace_call_count += 1;
    trace_last_duration_us = if dt_us > 0 { dt_us } else { 1 };
    if trace_logging_enabled {
        var msg: u8[>..] = [];
        format(msg, "span=", label, " duration_us=", trace_last_duration_us);
        let l = Logger { component: "kboot_trace", min_level: LOG_INFO, json_format: true };
        log_emit(l, LOG_INFO, msg[..], "");
    }
}

decorator Traced(label: const u8[:]) on fn {
    wrap {
        let _trace_t0 = time_ns();
        defer trace_record_span(label, _trace_t0);
        next()
    }
}

decorator TracedAsync(label: const u8[:]) on async fn {
    wrap {
        let _trace_t0 = time_ns();
        defer trace_record_span(label, _trace_t0);
        return await next();
    }
}
