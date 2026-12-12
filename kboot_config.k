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
}

fn clip127(s: const u8[:]) -> const u8[:] {
    return if s.len > 127 { s[..127] } else { s };
}

fn config_set(cfg: Config&, key: const u8[:], value: const u8[:]) {
    let k = clip127(trim(key));
    if k.len == 0 { return; }
    let off = cfg.arena.len;
    cfg.arena.append(value);
    for i in cfg.entries.len {
        if cfg.entries[i].key[..] == k {
            cfg.entries[i].val_off = off;
            cfg.entries[i].val_len = value.len;
            return;
        }
    }
    cfg.entries.push(ConfigEntry { key: k, val_off: off, val_len: value.len });
}

fn config_lookup_local(cfg: const Config&, key: const u8[:], out: u8[>..]&) -> bool {
    for i in cfg.entries.len {
        if cfg.entries[i].key[..] == key {
            let e = cfg.entries[i];
            out.append(cfg.arena[e.val_off..e.val_off + e.val_len]);
            return true;
        }
    }
    return false;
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

// Mask common credential prefixes (sk-, ks_, oa_, ghp_, Bearer ) in log strings.
fn redact_secrets(input: const u8[:], out: u8[>..]&) {
    var i: i64 = 0;
    while i < input.len {
        let rem = input[i..];
        var matched_prefix: i64 = 0;
        if starts_with(rem, "Bearer ") { matched_prefix = 7; }
        else if starts_with(rem, "sk-") { matched_prefix = 3; }
        else if starts_with(rem, "ks_") { matched_prefix = 3; }
        else if starts_with(rem, "oa_") { matched_prefix = 3; }
        else if starts_with(rem, "ghp_") { matched_prefix = 4; }
        else if starts_with(rem, "eyJ") && rem.len >= 20 { matched_prefix = 3; }

        if matched_prefix > 0 {
            if starts_with(rem, "Bearer ") {
                out.append("Bearer [REDACTED]");
                i += 7;
            } else {
                out.append("[REDACTED]");
                i += matched_prefix;
            }
            while i < input.len && is_token_char(input[i]) {
                i += 1;
            }
            continue;
        }
        out.push(input[i]);
        i += 1;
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
// Metrics Registry (Counters & Gauges + Prometheus Exposition)
// ---------------------------------------------------------------------------

struct MetricPoint {
    name: u8[..63] = "",
    kind: u8[..15] = "counter",
    value: i64 = 0,
}

root struct Metrics {
    points: MetricPoint[>..<] = [],
}

fn metric_inc(m: Metrics&, name: const u8[:], delta: i64) {
    let k = if name.len > 63 { name[..63] } else { name };
    for i in m.points.len {
        if m.points[i].name[..] == k {
            m.points[i].value += delta;
            return;
        }
    }
    m.points.push(MetricPoint { name: k, kind: "counter", value: delta });
}

fn metric_set(m: Metrics&, name: const u8[:], val: i64) {
    let k = if name.len > 63 { name[..63] } else { name };
    for i in m.points.len {
        if m.points[i].name[..] == k {
            m.points[i].value = val;
            m.points[i].kind = "gauge";
            return;
        }
    }
    m.points.push(MetricPoint { name: k, kind: "gauge", value: val });
}

fn metric_get(m: const Metrics&, name: const u8[:]) -> i64 {
    for i in m.points.len {
        if m.points[i].name[..] == name {
            return m.points[i].value;
        }
    }
    return 0;
}

fn metrics_render_prometheus(m: const Metrics&, out: u8[>..]&) {
    for i in m.points.len {
        let p = m.points[i];
        format(out, "# TYPE ", p.name[..], " ", p.kind[..], "\n");
        format(out, p.name[..], " ", p.value, "\n");
    }
}
