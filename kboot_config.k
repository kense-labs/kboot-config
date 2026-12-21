// KBoot Config & Observability — Layered configuration (.env + env + defaults),
// structured JSON logger with credential redaction, and Prometheus/JSON metrics.

namespace kboot_config;

import std;
import os;
import ffi;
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

fn clip_utf8(s: const u8[:], cap: i64) -> const u8[:] {
    if cap <= 0 { return s[..0]; }
    if s.len <= cap { return s; }
    var end = cap;
    while end > 0 && (s[end] & 0xC0) == 0x80 { end -= 1; }
    return s[..end];
}

fn clip127(s: const u8[:]) -> const u8[:] {
    return clip_utf8(s, 127);
}

fn next_pow2_cap(min_cap: i64, count: i64) -> i64 {
    var cap: i64 = 16;
    let target = if min_cap < 16 { 16 } else { min_cap };
    while cap < target { cap *= 2; }
    while (count * 3) >= (cap * 2) {
        cap *= 2;
    }
    return cap;
}

fn config_reindex(cfg: Config&, new_cap: i64) {
    let cap = next_pow2_cap(new_cap, cfg.entries.len);
    cfg.index.clear();
    cfg.index.resize(cap, 0);
    let mask = cap - 1;
    for i in cfg.entries.len {
        var slot = (hash(cfg.entries[i].key[..]) & (mask as u64)) as i64;
        for _ in cap {
            if cfg.index[slot] == 0 {
                cfg.index[slot] = i + 1;
                break;
            }
            slot = (slot + 1) & mask;
        }
    }
}

fn config_find_idx(cfg: const Config&, key: const u8[:]) -> i64 {
    let k = clip127(trim(key));
    if k.len == 0 { return -1; }
    if cfg.index.len == 0 {
        for i in cfg.entries.len {
            if cfg.entries[i].key[..] == k { return i; }
        }
        return -1;
    }
    let mask = cfg.index.len - 1;
    var slot = (hash(k) & (mask as u64)) as i64;
    for _ in cfg.index.len {
        let v = cfg.index[slot];
        if v == 0 { return -1; }
        let idx = v - 1;
        if cfg.entries[idx].key[..] == k { return idx; }
        slot = (slot + 1) & mask;
    }
    return -1;
}

fn config_compact_arena(cfg: Config&) {
    var live: i64 = 0;
    for i in cfg.entries.len { live += cfg.entries[i].val_len; }
    if cfg.arena.len <= 8192 || cfg.arena.len <= live * 2 { return; }
    var fresh: u8[>..] = [];
    for i in cfg.entries.len {
        let e = cfg.entries[i];
        let noff = fresh.len;
        fresh.append(cfg.arena[e.val_off..e.val_off + e.val_len]);
        cfg.entries[i].val_off = noff;
    }
    cfg.arena.clear();
    cfg.arena.append(fresh[..]);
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
        config_compact_arena(cfg);
        return;
    }
    let new_idx = cfg.entries.len;
    cfg.entries.push(ConfigEntry { key: k, val_off: off, val_len: value.len });
    if cfg.index.len == 0 {
        config_reindex(cfg, next_pow2_cap(16, cfg.entries.len));
    } else if (cfg.entries.len * 3) >= (cfg.index.len * 2) {
        config_reindex(cfg, cfg.index.len * 2);
    } else {
        let mask = cfg.index.len - 1;
        var slot = (hash(k) & (mask as u64)) as i64;
        for _ in cfg.index.len {
            if cfg.index[slot] == 0 {
                cfg.index[slot] = new_idx + 1;
                break;
            }
            slot = (slot + 1) & mask;
        }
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
    // Strip leading UTF-8 BOM if present
    if text.len >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
        pos = 3;
    }
    while pos < text.len {
        let nl = find(text[pos..], "\n");
        let end = if nl < 0 { text.len } else { pos + nl };
        var line = trim(text[pos..end]);
        pos = if nl < 0 { text.len } else { end + 1 };
        if line.len == 0 || line[0] == '#' { continue; }
        if starts_with(line, "export ") || starts_with(line, "export\t") {
            line = trim(line[7..]);
        }
        let eq = find(line, "=");
        if eq <= 0 { continue; }
        let key = trim(line[..eq]);
        var raw_val = trim(line[eq + 1..]);
        var unquoted: u8[>..] = [];
        var parsed_quoted = false;
        if raw_val.len >= 2 && raw_val[0] == '"' {
            var i: i64 = 1;
            var closed = false;
            while i < raw_val.len {
                if raw_val[i] == '"' { closed = true; i += 1; break; }
                if raw_val[i] == '\\' && i + 1 < raw_val.len {
                    let nx = raw_val[i + 1];
                    if nx == 'n' { unquoted.push('\n'); }
                    else if nx == 'r' { unquoted.push('\r'); }
                    else if nx == 't' { unquoted.push('\t'); }
                    else { unquoted.push(nx); }
                    i += 2;
                    continue;
                }
                unquoted.push(raw_val[i]);
                i += 1;
            }
            let tail = trim(raw_val[i..]);
            if closed && (tail.len == 0 || tail[0] == '#') {
                parsed_quoted = true;
            } else {
                unquoted.clear();
            }
        } else if raw_val.len >= 2 && raw_val[0] == '\'' {
            var i: i64 = 1;
            var closed = false;
            while i < raw_val.len {
                if raw_val[i] == '\'' { closed = true; i += 1; break; }
                unquoted.push(raw_val[i]);
                i += 1;
            }
            let tail = trim(raw_val[i..]);
            if closed && (tail.len == 0 || tail[0] == '#') {
                parsed_quoted = true;
            } else {
                unquoted.clear();
            }
        }
        if !parsed_quoted {
            // Strip empty-value comment (`KEY= # comment`) and unquoted inline comments (` #`, `\t#`)
            if raw_val.len > 0 && raw_val[0] == '#' {
                raw_val = raw_val[..0];
            } else {
                let h1 = find(raw_val, " #");
                let h2 = find(raw_val, "\t#");
                var cut = raw_val.len;
                if h1 >= 0 && h1 < cut { cut = h1; }
                if h2 >= 0 && h2 < cut { cut = h2; }
                if cut < raw_val.len { raw_val = trim(raw_val[..cut]); }
            }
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
    if s == "1" || cfg_eq_fold(s, "true") || cfg_eq_fold(s, "yes") || cfg_eq_fold(s, "on") { return true; }
    if s == "0" || cfg_eq_fold(s, "false") || cfg_eq_fold(s, "no") || cfg_eq_fold(s, "off") { return false; }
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
        report.missing.push(clip_utf8(key, 63));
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
           (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' ||
           c == '+' || c == '/' || c == '=' || c == ':' || c == '%' || c == '~';
}

fn is_word_char(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

fn cfg_eq_fold(a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in a.len {
        let ca = if a[i] >= 'A' && a[i] <= 'Z' { a[i] + 32 } else { a[i] };
        let cb = if b[i] >= 'A' && b[i] <= 'Z' { b[i] + 32 } else { b[i] };
        if ca != cb { return false; }
    }
    return true;
}

fn cfg_hex_val(c: u8) -> i32 {
    if c >= '0' && c <= '9' { return (c - '0') as i32; }
    if c >= 'a' && c <= 'f' { return (c - 'a' + 10) as i32; }
    if c >= 'A' && c <= 'F' { return (c - 'A' + 10) as i32; }
    return -1;
}

// Mask common credential prefixes (Bearer/Basic, sk-, ks_, ksac_, oa_, ghp_, JWT eyJ) in log strings.
// Fast-path: scans in bulk and copies unchanged input in a single append when clean.
fn redact_secrets(input: const u8[:], out: u8[>..]&) {
    var i: i64 = 0;
    var clean_start: i64 = 0;
    while i < input.len {
        let c = input[i];
        let cl = if c >= 'A' && c <= 'Z' { c + 32 } else { c };
        var pct_delim_before = false;
        if i >= 3 && input[i - 3] == '%' {
            let h1 = cfg_hex_val(input[i - 2]);
            let h2 = cfg_hex_val(input[i - 1]);
            if h1 >= 0 && h2 >= 0 {
                let dec = ((h1 << 4) | h2) as! u8;
                if !is_word_char(dec) { pct_delim_before = true; }
            }
        }
        let at_word_start = (i == 0) || !is_word_char(input[i - 1]) || pct_delim_before;
        var matched_prefix: i64 = 0;
        var scheme_label: const u8[:] = "";
        if at_word_start && cl == 'b' && i + 6 < input.len && cfg_eq_fold(input[i..i + 6], "bearer") {
            if input[i + 6] == ' ' || input[i + 6] == '\t' || input[i + 6] == '+' {
                matched_prefix = 7;
                scheme_label = "Bearer ";
            } else if i + 9 <= input.len && input[i + 6] == '%' &&
                      ((input[i + 7] == '2' && input[i + 8] == '0') || (input[i + 7] == '0' && input[i + 8] == '9')) {
                matched_prefix = 9;
                scheme_label = "Bearer ";
            }
        } else if at_word_start && cl == 'b' && i + 5 < input.len && cfg_eq_fold(input[i..i + 5], "basic") {
            if input[i + 5] == ' ' || input[i + 5] == '\t' || input[i + 5] == '+' {
                matched_prefix = 6;
                scheme_label = "Basic ";
            } else if i + 8 <= input.len && input[i + 5] == '%' &&
                      ((input[i + 6] == '2' && input[i + 7] == '0') || (input[i + 6] == '0' && input[i + 7] == '9')) {
                matched_prefix = 8;
                scheme_label = "Basic ";
            }
        } else if at_word_start && c == 's' && i + 3 <= input.len && input[i + 1] == 'k' && input[i + 2] == '-' {
            matched_prefix = 3;
        } else if at_word_start && c == 'k' && i + 5 <= input.len && input[i..i + 5] == "ksac_" {
            matched_prefix = 5;
        } else if at_word_start && c == 'k' && i + 3 <= input.len && input[i + 1] == 's' && input[i + 2] == '_' {
            matched_prefix = 3;
        } else if at_word_start && c == 'o' && i + 3 <= input.len && input[i + 1] == 'a' && input[i + 2] == '_' {
            matched_prefix = 3;
        } else if at_word_start && c == 'g' && i + 4 <= input.len && input[i..i + 4] == "ghp_" {
            matched_prefix = 4;
        } else if at_word_start && c == 'e' && i + 20 <= input.len && input[i + 1] == 'y' && input[i + 2] == 'J' {
            matched_prefix = 3;
        }

        if matched_prefix > 0 {
            if i > clean_start {
                out.append(input[clean_start..i]);
            }
            if scheme_label.len > 0 {
                out.append(scheme_label);
                i += matched_prefix;
                while i < input.len {
                    if input[i] == ' ' || input[i] == '\t' || input[i] == '+' {
                        i += 1;
                    } else if i + 3 <= input.len && input[i] == '%' &&
                              ((input[i + 1] == '2' && input[i + 2] == '0') || (input[i + 1] == '0' && input[i + 2] == '9')) {
                        i += 3;
                    } else {
                        break;
                    }
                }
                // Consume optional surrounding quotes or JSON-escaped quotes (e.g. Bearer "tok" or Bearer \"tok\")
                var q_esc = false;
                var q_ch: u8 = 0;
                if i + 1 < input.len && input[i] == '\\' && (input[i + 1] == '"' || input[i + 1] == '\'') {
                    q_esc = true;
                    q_ch = input[i + 1];
                    out.push('\\');
                    out.push(q_ch);
                    i += 2;
                } else if i < input.len && (input[i] == '"' || input[i] == '\'') {
                    q_ch = input[i];
                    out.push(q_ch);
                    i += 1;
                }
                out.append("[REDACTED]");
                while i < input.len && is_token_char(input[i]) {
                    i += 1;
                }
                if q_esc && i + 1 < input.len && input[i] == '\\' && input[i + 1] == q_ch {
                    out.push('\\');
                    out.push(q_ch);
                    i += 2;
                } else if q_ch != 0 && !q_esc && i < input.len && input[i] == q_ch {
                    out.push(q_ch);
                    i += 1;
                }
            } else {
                out.append("[REDACTED]");
                i += matched_prefix;
                while i < input.len && is_token_char(input[i]) {
                    i += 1;
                }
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

fn append_log_plain_sanitized(src: const u8[:], out: u8[>..]&) {
    for c in src {
        if c == '\r' || c == '\n' || c == 0 {
            out.push(' ');
        } else {
            out.push(c);
        }
    }
}

struct Logger {
    component: u8[..63] = "kboot",
    min_level: i32 = 20,
    json_format: bool = true,
}

checkfree fn level_name(lvl: i32) -> const u8[:] {
    if lvl <= LOG_DEBUG { return "DEBUG"; }
    if lvl <= LOG_INFO { return "INFO"; }
    if lvl <= LOG_WARN { return "WARN"; }
    return "ERROR";
}

// Structured log formatter with zero-cost K compile-time call-site `src_file()` / `src_line()`.
fn log_format_loc(l: const Logger&, level: i32, msg: const u8[:], trace_id: const u8[:],
                  out: u8[>..]&, file: const u8[:] = src_file(), line: i64 = src_line()) {
    var safe_msg: u8[>..] = [];
    redact_secrets(msg, safe_msg);
    var safe_trace: u8[>..] = [];
    if trace_id.len > 0 { redact_secrets(trace_id, safe_trace); }
    let ts_ms = time_ns() / 1000000;
    if l.json_format {
        out.append("{\"ts\":");
        json::format_int(out, ts_ms);
        out.append(",\"level\":");
        json::format_string(out, level_name(level));
        out.append(",\"component\":");
        json::format_string(out, l.component[..]);
        if file.len > 0 {
            out.append(",\"file\":");
            json::format_string(out, file);
            out.append(",\"line\":");
            json::format_int(out, line);
        }
        if safe_trace.len > 0 {
            out.append(",\"trace_id\":");
            json::format_string(out, safe_trace[..]);
        }
        out.append(",\"msg\":");
        json::format_string(out, safe_msg[..]);
        out.append("}\n");
    } else {
        out.push('[');
        out.append(level_name(level));
        out.append("] ");
        append_log_plain_sanitized(l.component[..], out);
        if file.len > 0 {
            out.push(' ');
            append_log_plain_sanitized(file, out);
            out.push(':');
            format(out, line);
        }
        if safe_trace.len > 0 {
            out.append(" trace=");
            append_log_plain_sanitized(safe_trace[..], out);
        }
        out.push(' ');
        append_log_plain_sanitized(safe_msg[..], out);
        out.push('\n');
    }
}

fn log_format(l: const Logger&, level: i32, msg: const u8[:], trace_id: const u8[:], out: u8[>..]&) {
    log_format_loc(l, level, msg, trace_id, out, "", 0);
}

fn log_emit_loc(l: const Logger&, level: i32, msg: const u8[:], trace_id: const u8[:],
                file: const u8[:] = src_file(), line: i64 = src_line()) {
    if level < l.min_level { return; }
    var buf: u8[>..] = [];
    log_format_loc(l, level, msg, trace_id, buf, file, line);
    write_stderr(buf[..]);
}

fn log_emit(l: const Logger&, level: i32, msg: const u8[:], trace_id: const u8[:]) {
    log_emit_loc(l, level, msg, trace_id, "", 0);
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
    let cap = next_pow2_cap(new_cap, m.points.len);
    m.index.clear();
    m.index.resize(cap, 0);
    let mask = cap - 1;
    for i in m.points.len {
        var slot = (hash(m.points[i].name[..]) & (mask as u64)) as i64;
        for _ in cap {
            if m.index[slot] == 0 {
                m.index[slot] = i + 1;
                break;
            }
            slot = (slot + 1) & mask;
        }
    }
}

fn metric_norm_key(name: const u8[:], out: u8[>..]&) {
    out.clear();
    sanitize_prom_name(name, out);
    if out.len > 63 { out.resize(63); }
}

fn metrics_find_idx(m: const Metrics&, name: const u8[:]) -> i64 {
    var nb: u8[>..] = [];
    metric_norm_key(name, nb);
    let k = nb[..];
    if m.index.len == 0 {
        for i in m.points.len {
            if m.points[i].name[..] == k { return i; }
        }
        return -1;
    }
    let mask = m.index.len - 1;
    var slot = (hash(k) & (mask as u64)) as i64;
    for _ in m.index.len {
        let v = m.index[slot];
        if v == 0 { return -1; }
        let idx = v - 1;
        if m.points[idx].name[..] == k { return idx; }
        slot = (slot + 1) & mask;
    }
    return -1;
}

fn metrics_ensure_idx(m: Metrics&, raw_name: const u8[:], kind: const u8[:]) -> i64 {
    var nb: u8[>..] = [];
    metric_norm_key(raw_name, nb);
    let k = nb[..];
    let existing = metrics_find_idx(m, k);
    if existing >= 0 { return existing; }
    let idx = m.points.len;
    m.points.push(MetricPoint { name: k, kind: kind, value: 0, count: 0, max_val: 0 });
    if m.index.len == 0 {
        metrics_reindex(m, next_pow2_cap(32, m.points.len));
    } else if (m.points.len * 3) >= (m.index.len * 2) {
        metrics_reindex(m, m.index.len * 2);
    } else {
        let mask = m.index.len - 1;
        var slot = (hash(k) & (mask as u64)) as i64;
        for _ in m.index.len {
            if m.index[slot] == 0 {
                m.index[slot] = idx + 1;
                break;
            }
            slot = (slot + 1) & mask;
        }
    }
    return idx;
}

let CFG_I64_MAX: i64 = 9223372036854775807;
let CFG_I64_MIN: i64 = -9223372036854775807 - 1;

fn sat_add_i64(a: i64, b: i64) -> i64 {
    if b > 0 && a > CFG_I64_MAX - b { return CFG_I64_MAX; }
    if b < 0 && a < CFG_I64_MIN - b { return CFG_I64_MIN; }
    return a + b;
}

fn metric_inc(m: Metrics&, name: const u8[:], delta: i64) {
    let idx = metrics_ensure_idx(m, name, "counter");
    if m.points[idx].kind[..] == "summary" { return; }
    if m.points[idx].kind[..] == "counter" && delta < 0 { return; }
    m.points[idx].value = sat_add_i64(m.points[idx].value, delta);
}

fn metric_set(m: Metrics&, name: const u8[:], val: i64) {
    let idx = metrics_ensure_idx(m, name, "gauge");
    m.points[idx].value = val;
    m.points[idx].kind = "gauge";
}

// Observe a latency/size sample (e.g. microseconds) into a Prometheus summary metric.
fn metric_observe(m: Metrics&, name: const u8[:], sample: i64) {
    let idx = metrics_ensure_idx(m, name, "summary");
    if m.points[idx].kind[..] != "summary" {
        m.points[idx].kind = "summary";
        m.points[idx].value = 0;
        m.points[idx].count = 0;
    }
    let first = (m.points[idx].count == 0);
    m.points[idx].value = sat_add_i64(m.points[idx].value, sample);
    m.points[idx].count = sat_add_i64(m.points[idx].count, 1);
    if first || sample > m.points[idx].max_val {
        m.points[idx].max_val = sample;
    }
}

fn metric_get(m: const Metrics&, name: const u8[:]) -> i64 {
    let idx = metrics_find_idx(m, name);
    return if idx >= 0 { m.points[idx].value } else { 0 };
}

fn sanitize_prom_name(name: const u8[:], out: u8[>..]&) {
    if name.len == 0 { out.append("_unnamed"); return; }
    let c0 = name[0];
    let ok0 = (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_' || c0 == ':';
    if !ok0 { out.push('_'); }
    for c in name {
        let ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                 (c >= '0' && c <= '9') || c == '_' || c == ':';
        out.push(if ok { c } else { '_' });
    }
}

fn metrics_render_prometheus(m: const Metrics&, out: u8[>..]&) {
    for i in m.points.len {
        let p = m.points[i];
        var sname: u8[>..] = [];
        sanitize_prom_name(p.name[..], sname);
        if p.kind[..] == "summary" {
            format(out, "# TYPE ", sname[..], " summary\n");
            format(out, sname[..], "_sum ", p.value, "\n");
            format(out, sname[..], "_count ", p.count, "\n");
            format(out, "# TYPE ", sname[..], "_max gauge\n");
            format(out, sname[..], "_max ", p.max_val, "\n");
        } else {
            format(out, "# TYPE ", sname[..], " ", p.kind[..], "\n");
            format(out, sname[..], " ", p.value, "\n");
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

checkfree fn hist_observe_us(h: LatencyHistogram&, us: i64) {
    let v = if us > 0 { us } else { 0 };
    h.sum_us = sat_add_i64(h.sum_us, v);
    h.count = sat_add_i64(h.count, 1);
    for i in 0..7 {
        if v <= HIST_BOUNDS_US[i] { h.buckets[i] = sat_add_i64(h.buckets[i], 1); }
    }
    h.buckets[7] = sat_add_i64(h.buckets[7], 1);
}

fn hist_render_prometheus(h: const LatencyHistogram&, name: const u8[:], out: u8[>..]&) {
    var sname: u8[>..] = [];
    sanitize_prom_name(name, sname);
    format(out, "# TYPE ", sname[..], " histogram\n");
    for i in 7 {
        format(out, sname[..], "_bucket{le=\"", HIST_BOUNDS_US[i], "\"} ", h.buckets[i], "\n");
    }
    format(out, sname[..], "_bucket{le=\"+Inf\"} ", h.buckets[7], "\n");
    format(out, sname[..], "_sum ", h.sum_us, "\n");
    format(out, sname[..], "_count ", h.count, "\n");
}

// ---------------------------------------------------------------------------
// Compile-Time AOP Tracing Wrapper Decorators (`wrap { next() }` / `await next()`)
// ---------------------------------------------------------------------------

var g_trace_atomic_buf: u8[32] = [0; 32];

fn trace_atomic_base() -> u64 {
    return (ffi::slice_ptr(g_trace_atomic_buf[..]) + 7) & 0xFFFFFFFFFFFFFFF8;
}

fn trace_set_logging_enabled(enabled: bool) {
    ffi::atomic_store_i64(trace_atomic_base() + 16, if enabled { 1 } else { 0 });
}

fn trace_is_logging_enabled() -> bool {
    return ffi::atomic_load_i64(trace_atomic_base() + 16) != 0;
}

fn trace_get_call_count() -> i64 {
    return ffi::atomic_load_i64(trace_atomic_base());
}

fn trace_get_last_duration_us() -> i64 {
    return ffi::atomic_load_i64(trace_atomic_base() + 8);
}

fn trace_record_span(label: const u8[:], start_ns: i64) {
    let dt_us = (clock_ns() - start_ns) / 1000;
    let dur_us = if dt_us > 0 { dt_us } else { 1 };
    let base = trace_atomic_base();
    let _ = ffi::atomic_add_i64(base, 1);
    ffi::atomic_store_i64(base + 8, dur_us);
    if ffi::atomic_load_i64(base + 16) != 0 {
        var msg: u8[>..] = [];
        format(msg, "span=", label, " duration_us=", dur_us);
        let l = Logger { component: "kboot_trace", min_level: LOG_INFO, json_format: true };
        log_emit(l, LOG_INFO, msg[..], "");
    }
}

decorator Traced(label: const u8[:]) on async fn {
    wrap {
        let _trace_t0 = clock_ns();
        defer trace_record_span(label, _trace_t0);
        return await next();
    }
}

decorator TracedSync(label: const u8[:]) on fn {
    wrap {
        let _trace_t0 = clock_ns();
        defer trace_record_span(label, _trace_t0);
        next()
    }
}

// ---------------------------------------------------------------------------
// Fluent UFCS Chaining API (`Config&`, `ConfigReport&`, `Metrics&`, `LatencyHistogram&`, `Logger`)
// ---------------------------------------------------------------------------

fn set(cfg: Config&, key: const u8[:], value: const u8[:]) -> Config& {
    config_set(cfg, key, value);
    return cfg;
}

fn load_dotenv(cfg: Config&, content: const u8[:], override_existing: bool = false) -> Config& {
    let _ = config_load_dotenv_str(cfg, content, override_existing);
    return cfg;
}

fn load_dotenv_file(cfg: Config&, path: const u8[:], override_existing: bool = false) -> bool {
    return config_load_dotenv_file(cfg, path, override_existing);
}

fn get(cfg: const Config&, key: const u8[:], default_val: const u8[:], out: u8[>..]&) {
    config_get(cfg, key, default_val, out);
}

fn get_override_first(cfg: const Config&, key: const u8[:], default_val: const u8[:], out: u8[>..]&) {
    config_get_override_first(cfg, key, default_val, out);
}

fn get_int(cfg: const Config&, key: const u8[:], default_val: i64) -> i64 {
    return config_get_int(cfg, key, default_val);
}

fn get_bool(cfg: const Config&, key: const u8[:], default_val: bool) -> bool {
    return config_get_bool(cfg, key, default_val);
}

fn require(cfg: const Config&, key: const u8[:], report: ConfigReport&, out: u8[>..]&) -> bool {
    return config_require(cfg, key, report, out);
}

fn ok(report: const ConfigReport&) -> bool { return config_report_ok(report); }
fn format_missing(report: const ConfigReport&, out: u8[>..]&) { config_report_format(report, out); }

fn inc(m: Metrics&, name: const u8[:], delta: i64 = 1) -> Metrics& {
    metric_inc(m, name, delta);
    return m;
}

fn set(m: Metrics&, name: const u8[:], val: i64) -> Metrics& {
    metric_set(m, name, val);
    return m;
}

fn observe(m: Metrics&, name: const u8[:], sample: i64) -> Metrics& {
    metric_observe(m, name, sample);
    return m;
}

fn get(m: const Metrics&, name: const u8[:]) -> i64 { return metric_get(m, name); }
fn render_prometheus(m: const Metrics&, out: u8[>..]&) { metrics_render_prometheus(m, out); }

fn observe_us(h: LatencyHistogram&, us: i64) -> LatencyHistogram& {
    hist_observe_us(h, us);
    return h;
}

fn render_prometheus(h: const LatencyHistogram&, name: const u8[:], out: u8[>..]&) {
    hist_render_prometheus(h, name, out);
}

fn debug(l: Logger, msg: const u8[:], trace_id: const u8[:] = "",
         file: const u8[:] = src_file(), line: i64 = src_line()) {
    log_emit_loc(l, LOG_DEBUG, msg, trace_id, file, line);
}
fn info(l: Logger, msg: const u8[:], trace_id: const u8[:] = "",
        file: const u8[:] = src_file(), line: i64 = src_line()) {
    log_emit_loc(l, LOG_INFO, msg, trace_id, file, line);
}
fn warn(l: Logger, msg: const u8[:], trace_id: const u8[:] = "",
        file: const u8[:] = src_file(), line: i64 = src_line()) {
    log_emit_loc(l, LOG_WARN, msg, trace_id, file, line);
}
fn error(l: Logger, msg: const u8[:], trace_id: const u8[:] = "",
         file: const u8[:] = src_file(), line: i64 = src_line()) {
    log_emit_loc(l, LOG_ERROR, msg, trace_id, file, line);
}

// ---------------------------------------------------------------------------
// Kense OS Observability: OTLP/JSON Spans, Pool Prometheus Export & Diagnostics
// ---------------------------------------------------------------------------

struct OtlpSpan {
    trace_id: u8[..32] = "",
    span_id: u8[..16] = "",
    parent_span_id: u8[..16] = "",
    name: u8[..127] = "",
    service: u8[..63] = "kboot",
    start_ns: i64 = 0,
    end_ns: i64 = 0,
    status_code: i32 = 1, // 1=OK, 2=ERROR per OTLP spec
    attr_key: u8[..63] = "",
    attr_val: u8[..127] = "",
}

// Format a single OTLP/JSON ExportTraceServiceRequest payload for KObserve / OpenTelemetry Collector.
fn otlp_span_format_json(s: const OtlpSpan&, out: u8[>..]&) {
    out.append("{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":");
    json::format_string(out, s.service[..]);
    out.append("}}]},\"scopeSpans\":[{\"scope\":{\"name\":\"kboot\"},\"spans\":[{\"traceId\":");
    json::format_string(out, s.trace_id[..]);
    out.append(",\"spanId\":"); json::format_string(out, s.span_id[..]);
    if s.parent_span_id.len > 0 {
        out.append(",\"parentSpanId\":"); json::format_string(out, s.parent_span_id[..]);
    }
    out.append(",\"name\":"); json::format_string(out, s.name[..]);
    out.append(",\"startTimeUnixNano\":\""); format(out, s.start_ns);
    out.append("\",\"endTimeUnixNano\":\""); format(out, s.end_ns);
    out.append("\",\"status\":{\"code\":"); format(out, s.status_code);
    out.push('}');
    if s.attr_key.len > 0 {
        out.append(",\"attributes\":[{\"key\":"); json::format_string(out, s.attr_key[..]);
        out.append(",\"value\":{\"stringValue\":"); json::format_string(out, s.attr_val[..]);
        out.append("}}]");
    }
    out.append("}]}]}]}");
}

// Append standard KBoot DB connection pool gauges & counters in Prometheus text exposition format.
fn metrics_append_pool_prometheus(active_conns: i64, idle_conns: i64, total_checkouts: i64,
                                  total_resets: i64, evicted_dirty: i64, rejected_stale: i64,
                                  out: u8[>..]&) {
    out.append("# TYPE kboot_db_pool_active_connections gauge\nkboot_db_pool_active_connections ");
    format(out, active_conns);
    out.append("\n# TYPE kboot_db_pool_idle_connections gauge\nkboot_db_pool_idle_connections ");
    format(out, idle_conns);
    out.append("\n# TYPE kboot_db_pool_checkouts_total counter\nkboot_db_pool_checkouts_total ");
    format(out, total_checkouts);
    out.append("\n# TYPE kboot_db_pool_session_resets_total counter\nkboot_db_pool_session_resets_total ");
    format(out, total_resets);
    out.append("\n# TYPE kboot_db_pool_evicted_dirty_total counter\nkboot_db_pool_evicted_dirty_total ");
    format(out, evicted_dirty);
    out.append("\n# TYPE kboot_db_pool_stale_releases_rejected_total counter\nkboot_db_pool_stale_releases_rejected_total ");
    format(out, rejected_stale);
    out.push('\n');
}

fn cfg_is_sensitive_key(key: const u8[:]) -> bool {
    var low: u8[>..] = [];
    for i in key.len {
        let c = key[i];
        low.push(if c >= 'A' && c <= 'Z' { c + 32 } else { c });
    }
    let s = low[..];
    return find(s, "secret") >= 0 || find(s, "password") >= 0 ||
           find(s, "token") >= 0 || find(s, "key") >= 0 ||
           find(s, "dsn") >= 0 || find(s, "auth") >= 0;
}

// Render an Actuator-style secret-redacted runtime diagnostics JSON snapshot.
fn diagnostics_snapshot_json(service_name: const u8[:], version: const u8[:],
                             cfg: const Config&, m: const Metrics&, out: u8[>..]&) {
    out.append("{\"service\":"); json::format_string(out, service_name);
    out.append(",\"version\":"); json::format_string(out, version);
    out.append(",\"trace_calls\":"); format(out, trace_get_call_count());
    out.append(",\"trace_last_us\":"); format(out, trace_get_last_duration_us());
    out.append(",\"config\":{");
    for i in cfg.entries.len {
        if i > 0 { out.push(','); }
        let k = cfg.entries[i].key[..];
        json::format_string(out, k);
        out.push(':');
        if cfg_is_sensitive_key(k) {
            out.append("\"[REDACTED]\"");
        } else {
            let off = cfg.entries[i].val_off;
            let vlen = cfg.entries[i].val_len;
            json::format_string(out, cfg.arena[off..off + vlen]);
        }
    }
    out.append("},\"metrics\":{");
    for i in m.points.len {
        if i > 0 { out.push(','); }
        json::format_string(out, m.points[i].name[..]);
        out.push(':');
        format(out, m.points[i].value);
    }
    out.append("}}");
}

// ---------------------------------------------------------------------------
// Dynamic Runtime Log Level, Request-Scoped MDC JSON Logging & OTLP Batcher
// ---------------------------------------------------------------------------

var g_runtime_log_buf: u8[16] = [0; 16];
var g_runtime_log_set: bool = false;

fn runtime_log_ptr() -> u64 {
    return (ffi::slice_ptr(g_runtime_log_buf[..]) + 7) & 0xFFFFFFFFFFFFFFF8;
}

// Dynamically adjust the active log level at runtime without restarting the service.
// Pass -1 to restore each Logger's configured `min_level`.
fn log_set_runtime_level(level: i32) {
    g_runtime_log_set = (level >= 0);
    ffi::atomic_store_i64(runtime_log_ptr(), level);
}

fn log_get_runtime_level() -> i32 {
    if !g_runtime_log_set { return -1; }
    return ffi::atomic_load_i64(runtime_log_ptr()) as! i32;
}

struct MdcContext {
    trace_id: u8[..32] = "",
    span_id: u8[..16] = "",
    org_id: u8[..63] = "",
    project_id: u8[..63] = "",
    request_id: u8[..63] = "",
    actor_id: u8[..63] = "",
}

// Format a request-scoped MDC JSON log line honoring dynamic runtime level and redacting sensitive extras.
// Returns false if filtered out by log level.
fn log_mdc_format_json(l: const Logger&, level: i32, mdc: const MdcContext&, msg: const u8[:],
                       extra_key: const u8[:], extra_val: const u8[:], out: u8[>..]&) -> bool {
    let rt_lvl = log_get_runtime_level();
    let eff_min = if rt_lvl >= 0 { rt_lvl } else { l.min_level };
    if level < eff_min { return false; }

    var safe_msg: u8[>..] = [];
    redact_secrets(msg, safe_msg);
    let ts_ms = time_ns() / 1000000;
    out.append("{\"ts\":"); json::format_int(out, ts_ms);
    out.append(",\"level\":"); json::format_string(out, level_name(level));
    out.append(",\"component\":"); json::format_string(out, l.component[..]);
    if mdc.trace_id.len > 0 { out.append(",\"trace_id\":"); json::format_string(out, mdc.trace_id[..]); }
    if mdc.span_id.len > 0 { out.append(",\"span_id\":"); json::format_string(out, mdc.span_id[..]); }
    if mdc.org_id.len > 0 { out.append(",\"org_id\":"); json::format_string(out, mdc.org_id[..]); }
    if mdc.project_id.len > 0 { out.append(",\"project_id\":"); json::format_string(out, mdc.project_id[..]); }
    if mdc.request_id.len > 0 { out.append(",\"request_id\":"); json::format_string(out, mdc.request_id[..]); }
    if mdc.actor_id.len > 0 { out.append(",\"actor_id\":"); json::format_string(out, mdc.actor_id[..]); }
    out.append(",\"msg\":"); json::format_string(out, safe_msg[..]);
    if extra_key.len > 0 {
        out.push(',');
        json::format_string(out, extra_key);
        out.push(':');
        if cfg_is_sensitive_key(extra_key) {
            out.append("\"[REDACTED]\"");
        } else {
            var sv: u8[>..] = [];
            redact_secrets(extra_val, sv);
            json::format_string(out, sv[..]);
        }
    }
    out.append("}\n");
    return true;
}

struct OtlpBatcher {
    service: u8[..63] = "kboot",
    max_batch: i64 = 64,
    dropped: i64 = 0,
    spans: OtlpSpan[>..<] = [],
}

fn otlp_batch_add(b: OtlpBatcher&, span: OtlpSpan) -> bool {
    let cap = if b.max_batch > 0 { b.max_batch } else { 64 };
    if b.spans.len >= cap {
        b.dropped += 1;
        return false;
    }
    b.spans.push(span);
    return true;
}

// Render all buffered spans as a single standard OTLP/JSON ExportTraceServiceRequest payload.
fn otlp_batch_render_json(b: const OtlpBatcher&, out: u8[>..]&) -> i64 {
    out.append("{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":");
    json::format_string(out, b.service[..]);
    out.append("}}]},\"scopeSpans\":[{\"scope\":{\"name\":\"kboot\"},\"spans\":[");
    for i in b.spans.len {
        if i > 0 { out.push(','); }
        let s = b.spans[i];
        out.append("{\"traceId\":"); json::format_string(out, s.trace_id[..]);
        out.append(",\"spanId\":"); json::format_string(out, s.span_id[..]);
        if s.parent_span_id.len > 0 {
            out.append(",\"parentSpanId\":"); json::format_string(out, s.parent_span_id[..]);
        }
        out.append(",\"name\":"); json::format_string(out, s.name[..]);
        out.append(",\"startTimeUnixNano\":\""); format(out, s.start_ns);
        out.append("\",\"endTimeUnixNano\":\""); format(out, s.end_ns);
        out.append("\",\"status\":{\"code\":"); format(out, s.status_code);
        out.push('}');
        if s.attr_key.len > 0 {
            out.append(",\"attributes\":[{\"key\":"); json::format_string(out, s.attr_key[..]);
            out.append(",\"value\":{\"stringValue\":"); json::format_string(out, s.attr_val[..]);
            out.append("}}]");
        }
        out.push('}');
    }
    out.append("]}]}]}");
    return b.spans.len;
}

fn otlp_batch_clear(b: OtlpBatcher&) {
    b.spans.clear();
}

// ---------------------------------------------------------------------------
// P2: Latency Histogram (P50/P95/P99 + Prometheus) & KMQ Lag Alert Evaluator
// ---------------------------------------------------------------------------

struct LatencyHist {
    name: u8[..63] = "http_request_duration_us",
    // Upper bounds (microseconds): 1ms, 5ms, 20ms, 100ms, 500ms, +Inf
    buckets: i64[6] = [0; 6],
    count: i64 = 0,
    sum_us: i64 = 0,
}

fn hist_observe_us(h: LatencyHist&, dur_us: i64) {
    let d = if dur_us < 0 { 0 } else { dur_us };
    h.count += 1;
    h.sum_us += d;
    if d <= 1000 { h.buckets[0] += 1; }
    if d <= 5000 { h.buckets[1] += 1; }
    if d <= 20000 { h.buckets[2] += 1; }
    if d <= 100000 { h.buckets[3] += 1; }
    if d <= 500000 { h.buckets[4] += 1; }
    h.buckets[5] += 1;
}

fn hist_quantile_upper_us(h: const LatencyHist&, pct: i64) -> i64 {
    if h.count <= 0 { return 0; }
    let target = (h.count * pct + 99) / 100;
    let bounds: i64[6] = [1000, 5000, 20000, 100000, 500000, 1000000];
    for i in 6 {
        if h.buckets[i] >= target { return bounds[i]; }
    }
    return 1000000;
}

fn hist_render_prometheus(h: const LatencyHist&, out: u8[>..]&) {
    let labels: const u8[:][6] = ["1000", "5000", "20000", "100000", "500000", "+Inf"];
    format(out, "# TYPE ", h.name[..], " histogram\n");
    for i in 6 {
        format(out, h.name[..], "_bucket{le=\"", labels[i], "\"} ", h.buckets[i], "\n");
    }
    format(out, h.name[..], "_sum ", h.sum_us, "\n", h.name[..], "_count ", h.count, "\n");
}

// ---------------------------------------------------------------------------
// Compile-Time Typed `@ConfigProps` Binding, Profiles & W3C Trace Context
// ---------------------------------------------------------------------------

decorator ConfigProps(prefix: const u8[:]) on struct;
decorator ConfigKey(key: const u8[:]) on field;
decorator ConfigRequired() on field;

fn cfg_append_upper(src: const u8[:], out: u8[>..]&) {
    for c in src {
        if c >= 'a' && c <= 'z' { out.push(c - 32); }
        else { out.push(c); }
    }
}

fn cfg_assign_field(raw: const u8[:], target: i64&) -> bool {
    let v, ok = parse_int(trim(raw), 10);
    if !ok { return false; }
    target = v;
    return true;
}

fn cfg_assign_field(raw: const u8[:], target: i32&) -> bool {
    let v, ok = parse_int(trim(raw), 10);
    if !ok || v < -2147483648 || v > 2147483647 { return false; }
    target = v as! i32;
    return true;
}

fn cfg_assign_field(raw: const u8[:], target: bool&) -> bool {
    let s = trim(raw);
    if s == "1" || cfg_eq_fold(s, "true") || cfg_eq_fold(s, "yes") || cfg_eq_fold(s, "on") {
        target = true;
        return true;
    }
    if s == "0" || cfg_eq_fold(s, "false") || cfg_eq_fold(s, "no") || cfg_eq_fold(s, "off") {
        target = false;
        return true;
    }
    return false;
}

fn cfg_assign_field(raw: const u8[:], target: u8[>..]&) -> bool {
    target.clear();
    target.append(raw);
    return true;
}

fn cfg_assign_field<S>(raw: const u8[:], target: S&) -> bool {
    if target.cap > 0 && raw.len > target.cap { return false; }
    target.clear();
    target.append(raw);
    return true;
}

// Resolve active deployment profile (`KBOOT_PROFILE` -> `APP_ENV` -> `"dev"`).
fn config_active_profile(cfg: const Config&, out: u8[>..]&) {
    let start = out.len;
    config_get(cfg, "KBOOT_PROFILE", "", out);
    if out.len > start { return; }
    config_get(cfg, "APP_ENV", "dev", out);
}

fn config_is_profile(cfg: const Config&, name: const u8[:]) -> bool {
    var cur: u8[>..] = [];
    config_active_profile(cfg, cur);
    return cfg_eq_fold(trim(cur[..]), name);
}

// Compile-time zero-reflection typed configuration binding (`@ConfigProps("DB")` -> `DB_HOST`, `DB_PORT`, ...).
// Collects every missing `@ConfigRequired` or unparseable key into `report` for fail-fast startup.
fn config_bind_props<T>(cfg: const Config&, report: ConfigReport&, out: T&) -> bool {
    let props_meta = decorator_metadata<ConfigProps, T>();
    let prefix = props_meta.prefix;
    var all_ok = true;
    const for <N, A> in fields<T> {
        var env_key: u8[>..] = [];
        var has_custom = false;
        const for <KN, KA, KM> in decorated<ConfigKey, T> {
            const if KN == N {
                env_key.append(KM.key);
                has_custom = true;
            }
        }
        if !has_custom {
            if prefix.len > 0 {
                cfg_append_upper(prefix[..], env_key);
                env_key.push('_');
            }
            cfg_append_upper(N, env_key);
        }
        var is_req = false;
        const for <RN, RA, RM> in decorated<ConfigRequired, T> {
            const if RN == N { is_req = true; }
        }
        var raw: u8[>..] = [];
        let found = env(env_key[..], raw) || config_lookup_local(cfg, env_key[..], raw);
        if found && raw.len > 0 {
            if !cfg_assign_field(raw[..], out.A) {
                report.missing.push(clip_utf8(env_key[..], 63));
                all_ok = false;
            }
        } else if is_req {
            report.missing.push(clip_utf8(env_key[..], 63));
            all_ok = false;
        }
    }
    return all_ok;
}

fn bind_props<T>(cfg: const Config&, report: ConfigReport&, out: T&) -> bool {
    return config_bind_props(cfg, report, out);
}

// W3C Trace Context Level 1 (`traceparent`: `00-<32hex>-<16hex>-<2hex>`).
struct TraceContext {
    trace_id: u8[..32] = "",
    span_id: u8[..16] = "",
    parent_span_id: u8[..16] = "",
    sampled: bool = true,
}

checkfree fn w3c_is_lower_hex_nonzero(s: const u8[:]) -> bool {
    guard s.len > 0 else { return false; }
    var nonzero = false;
    for i in 0..s.len {
        let c = s[i];
        let is_hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        guard is_hex else { return false; }
        if c != '0' { nonzero = true; }
    }
    return nonzero;
}

checkfree fn w3c_hex_nibble(c: u8) -> i32 {
    if c >= '0' && c <= '9' { return (c - '0') as i32; }
    if c >= 'a' && c <= 'f' { return (c - 'a' + 10) as i32; }
    return -1;
}

// Parse a W3C Trace Context `traceparent` header strictly (55 bytes, rejects version `ff` and all-zero IDs).
checkfree fn w3c_parse_traceparent(hdr: const u8[:], out: TraceContext&) -> bool {
    guard hdr.len == 55 else { return false; }
    guard hdr[2] == '-' && hdr[35] == '-' && hdr[52] == '-' else { return false; }
    let v0 = w3c_hex_nibble(hdr[0]);
    let v1 = w3c_hex_nibble(hdr[1]);
    guard v0 >= 0 && v1 >= 0 && !(v0 == 15 && v1 == 15) else { return false; }
    let tid = hdr[3..35];
    let pid = hdr[36..52];
    guard w3c_is_lower_hex_nonzero(tid) && w3c_is_lower_hex_nonzero(pid) else { return false; }
    let f0 = w3c_hex_nibble(hdr[53]);
    let f1 = w3c_hex_nibble(hdr[54]);
    guard f0 >= 0 && f1 >= 0 else { return false; }
    out.trace_id = tid;
    out.span_id = pid;
    out.parent_span_id = "";
    out.sampled = ((f1 & 1) != 0);
    return true;
}

fn w3c_format_traceparent(tc: const TraceContext&, out: u8[>..]&) {
    out.append("00-");
    out.append(tc.trace_id[..]);
    out.push('-');
    out.append(tc.span_id[..]);
    out.append(if tc.sampled { "-01" } else { "-00" });
}

fn w3c_rand_hex(n_bytes: i64, out: u8[>..]&) {
    let hex = "0123456789abcdef";
    var raw: u8[16] = [0; 16];
    let take = if n_bytes > 16 { 16 } else if n_bytes < 1 { 1 } else { n_bytes };
    if !random_bytes(raw[..take]) {
        let s1 = random_seed() ^ (clock_ns() as! u64);
        let s2 = random_seed() ^ (time_ns() as! u64);
        for i in 8 {
            raw[i] = ((s1 >> ((i * 8) as u64)) & 0xFF) as! u8;
            raw[8 + i] = ((s2 >> ((i * 8) as u64)) & 0xFF) as! u8;
        }
    }
    var nonzero = false;
    for i in take { if raw[i] != 0 { nonzero = true; } }
    if !nonzero { raw[0] = 1; }
    for i in take {
        out.push(hex[(raw[i] >> 4) as i64]);
        out.push(hex[(raw[i] & 0x0F) as i64]);
    }
}

fn w3c_new_root_context(sampled: bool = true) -> TraceContext {
    var tid: u8[>..] = [];
    var sid: u8[>..] = [];
    w3c_rand_hex(16, tid);
    w3c_rand_hex(8, sid);
    return TraceContext {
        trace_id: tid[..32],
        span_id: sid[..16],
        parent_span_id: "",
        sampled: sampled,
    };
}

// Continue an inbound W3C `traceparent` (preserving `trace_id`, moving caller `span_id` to `parent_span_id`,
// minting a fresh 64-bit `span_id`) or start a new root TraceContext when absent/invalid.
fn w3c_child_context(incoming_traceparent: const u8[:]) -> TraceContext {
    var parsed = TraceContext { .. };
    if w3c_parse_traceparent(trim(incoming_traceparent), parsed) {
        var sid: u8[>..] = [];
        w3c_rand_hex(8, sid);
        return TraceContext {
            trace_id: parsed.trace_id,
            span_id: sid[..16],
            parent_span_id: parsed.span_id,
            sampled: parsed.sampled,
        };
    }
    return w3c_new_root_context(true);
}

// KObserve consumer lag evaluator: returns true and formats alert JSON when `latest_offset - committed_offset >= threshold`.
fn obs_check_lag_alert(service: const u8[:], topic: const u8[:], latest_offset: i64,
                       committed_offset: i64, threshold: i64, alert_json_out: u8[>..]&) -> bool {
    let lag = if latest_offset > committed_offset { latest_offset - committed_offset } else { 0 };
    if threshold <= 0 || lag < threshold { return false; }
    alert_json_out.clear();
    alert_json_out.append("{\"alert\":\"consumer_lag_high\",\"service\":");
    json::format_string(alert_json_out, service);
    alert_json_out.append(",\"topic\":");
    json::format_string(alert_json_out, topic);
    alert_json_out.append(",\"lag\":"); format(alert_json_out, lag);
    alert_json_out.append(",\"threshold\":"); format(alert_json_out, threshold);
    alert_json_out.push('}');
    return true;
}

// ---------------------------------------------------------------------------
// Declarative `@HealthCheck` Actuator Probes & RAII `SpanGuard` (`using`)
// ---------------------------------------------------------------------------

decorator HealthCheck(name: const u8[:]) on async fn;
decorator HealthCheckSync(name: const u8[:]) on fn;

struct SpanGuard {
    span: OtlpSpan = OtlpSpan { .. },
    start_mono_ns: i64 = 0,
    finished: bool = false,
}

fn span_start(service: const u8[:], name: const u8[:], tc: const TraceContext&,
              attr_key: const u8[:] = "", attr_val: const u8[:] = "") -> SpanGuard {
    let now_wall = time_ns();
    let now_mono = clock_ns();
    return SpanGuard {
        span: OtlpSpan {
            trace_id: tc.trace_id,
            span_id: tc.span_id,
            parent_span_id: tc.parent_span_id,
            name: clip_utf8(name, 127),
            service: clip_utf8(service, 63),
            start_ns: now_wall,
            end_ns: now_wall,
            status_code: 1,
            attr_key: clip_utf8(attr_key, 63),
            attr_val: clip_utf8(attr_val, 127),
        },
        start_mono_ns: now_mono,
        finished: false,
    };
}

fn span_mark_error(g: SpanGuard&, detail: const u8[:] = "") {
    g.span.status_code = 2;
    if detail.len > 0 && g.span.attr_key.len == 0 {
        g.span.attr_key = "error.message";
        g.span.attr_val = clip_utf8(detail, 127);
    }
}

fn span_seal(g: SpanGuard&) {
    if g.finished { return; }
    let elapsed_ns = clock_ns() - g.start_mono_ns;
    let dur_ns = if elapsed_ns > 0 { elapsed_ns } else { 0 };
    g.span.end_ns = g.span.start_ns + dur_ns;
    g.finished = true;
    trace_record_span(g.span.name[..], g.start_mono_ns);
}

fn span_finish_into(g: SpanGuard&, batcher: OtlpBatcher&) -> bool {
    span_seal(g);
    return otlp_batch_add(batcher, g.span);
}

fn dispose(g: SpanGuard&) {
    span_seal(g);
}

// Declarative Async-First Application Lifecycle Hooks (`namespace kboot_lifecycle`)
decorator OnStart(name: const u8[:]) on async fn;
decorator OnStartSync(name: const u8[:]) on fn;
decorator OnShutdown(name: const u8[:]) on async fn;
decorator OnShutdownSync(name: const u8[:]) on fn;

// ---------------------------------------------------------------------------
// Deterministic Feature Flags, Progressive Rollout & Kill-Switch (`FeatureFlagSet`)
// ---------------------------------------------------------------------------

struct FeatureFlag {
    key: u8[..63] = "",
    enabled: bool = false,
    killed: bool = false,
    rollout_pct: i32 = 0,
    allow_csv: u8[..255] = "",
}

struct FeatureFlagSet {
    flags: FeatureFlag[64] = [FeatureFlag { .. }; 64],
    count: i32 = 0,
    generation: i64 = 0,
}

// Deterministic 0..99 rollout bucket via FNV-1a 64-bit over `<flag_key>:<subject_id>`.
fn flag_rollout_bucket(flag_key: const u8[:], subject_id: const u8[:]) -> i32 {
    var h: u64 = 14695981039346656037;
    let prime: u64 = 1099511628211;
    for i in flag_key.len {
        h ^= flag_key[i];
        h *= prime;
    }
    h ^= ':';
    h *= prime;
    for i in subject_id.len {
        h ^= subject_id[i];
        h *= prime;
    }
    return (h % 100) as! i32;
}

fn flag_csv_contains(csv: const u8[:], needle: const u8[:]) -> bool {
    if csv.len == 0 || needle.len == 0 { return false; }
    var pos: i64 = 0;
    while pos < csv.len {
        var end = pos;
        while end < csv.len && csv[end] != ',' { end += 1; }
        let tok = trim(csv[pos..end]);
        if tok == needle { return true; }
        pos = end + 1;
    }
    return false;
}

fn flag_find_idx(set: const FeatureFlagSet&, key: const u8[:]) -> i32 {
    for i in set.count {
        if set.flags[i].key[..] == key { return i; }
    }
    return -1;
}

fn flag_set(set: FeatureFlagSet&, key: const u8[:], enabled: bool,
            rollout_pct: i32 = 100, allow_csv: const u8[:] = "") -> bool {
    if key.len == 0 { return false; }
    let pct = if rollout_pct < 0 { 0 } else if rollout_pct > 100 { 100 } else { rollout_pct };
    var idx = flag_find_idx(set, key);
    if idx < 0 {
        if set.count >= 64 { return false; }
        idx = set.count;
        set.count += 1;
    }
    set.flags[idx] = FeatureFlag {
        key: clip_utf8(key, 63),
        enabled: enabled,
        killed: false,
        rollout_pct: pct,
        allow_csv: clip_utf8(allow_csv, 255),
    };
    set.generation += 1;
    return true;
}

fn flag_kill(set: FeatureFlagSet&, key: const u8[:], killed: bool = true) -> bool {
    let idx = flag_find_idx(set, key);
    if idx < 0 { return false; }
    set.flags[idx].killed = killed;
    set.generation += 1;
    return true;
}

fn flag_is_enabled(set: const FeatureFlagSet&, key: const u8[:], subject_id: const u8[:] = "") -> bool {
    let idx = flag_find_idx(set, key);
    if idx < 0 { return false; }
    let f = set.flags[idx];
    if f.killed || !f.enabled { return false; }
    if subject_id.len > 0 && flag_csv_contains(f.allow_csv[..], subject_id) {
        return true;
    }
    if f.rollout_pct <= 0 { return false; }
    if f.rollout_pct >= 100 { return true; }
    if subject_id.len == 0 { return false; }
    return flag_rollout_bucket(key, subject_id) < f.rollout_pct;
}

// Load feature flags from Config keys prefixed with `prefix` (e.g. `FLAG_NEW_CHECKOUT=25`, `=on`, `=off`, `=kill`).
fn flag_load_from_config(set: FeatureFlagSet&, cfg: const Config&, prefix: const u8[:] = "FLAG_") -> i32 {
    var loaded: i32 = 0;
    for i in cfg.entries.len {
        let k = cfg.entries[i].key[..];
        if starts_with(k, prefix) && k.len > prefix.len {
            let name = k[prefix.len..];
            let e = cfg.entries[i];
            let v = trim(cfg.arena[e.val_off..e.val_off + e.val_len]);
            if v == "kill" || v == "KILL" {
                let _ = flag_set(set, name, false, 0);
                let _ = flag_kill(set, name, true);
                loaded += 1;
            } else if v == "true" || v == "on" || v == "1" {
                if flag_set(set, name, true, 100) { loaded += 1; }
            } else if v == "false" || v == "off" || v == "0" {
                if flag_set(set, name, false, 0) { loaded += 1; }
            } else {
                var pct: i32 = 0;
                var ok_num = v.len > 0 && v.len <= 3;
                for j in v.len {
                    if v[j] < '0' || v[j] > '9' { ok_num = false; break; }
                    pct = pct * 10 + (v[j] - '0');
                }
                if ok_num && pct >= 0 && pct <= 100 {
                    if flag_set(set, name, pct > 0, pct) { loaded += 1; }
                }
            }
        }
    }
    return loaded;
}

// ---------------------------------------------------------------------------
// Compile-Time AOP Decorators: `@Timed` / `@TimedSync` & `@AuditLog` / `@AuditLogSync`
// (Zero-reflection `wrap { await next() }` / `wrap { next() }` aspects)
// ---------------------------------------------------------------------------

// Atomic AOP telemetry slab (6 x i64 words = 48 bytes):
// [0]=timed_count, [1]=timed_last_ns, [2]=timed_total_ns,
// [3]=audit_count, [4]=audit_last_ns, [5]=audit_log_enabled
var g_aop_slab: u64 = 0;

fn aop_slab() -> u64 {
    if g_aop_slab == 0 {
        let p = ffi::alloc(48);
        if p != 0 {
            for i in 6 { ffi::atomic_store_i64(p + (i as u64) * 8, 0); }
            g_aop_slab = p;
        }
    }
    return g_aop_slab;
}

fn aop_reset_stats() {
    let p = aop_slab();
    if p == 0 { return; }
    for i in 5 { ffi::atomic_store_i64(p + (i as u64) * 8, 0); }
}

fn aop_set_audit_logging(enabled: bool) {
    let p = aop_slab();
    if p != 0 { ffi::atomic_store_i64(p + 40, if enabled { 1 } else { 0 }); }
}

fn aop_timed_count() -> i64 {
    let p = aop_slab();
    return if p != 0 { ffi::atomic_load_i64(p + 0) } else { 0 };
}

fn aop_timed_last_ns() -> i64 {
    let p = aop_slab();
    return if p != 0 { ffi::atomic_load_i64(p + 8) } else { 0 };
}

fn aop_timed_total_ns() -> i64 {
    let p = aop_slab();
    return if p != 0 { ffi::atomic_load_i64(p + 16) } else { 0 };
}

fn aop_audit_count() -> i64 {
    let p = aop_slab();
    return if p != 0 { ffi::atomic_load_i64(p + 24) } else { 0 };
}

fn aop_record_timed(metric: const u8[:], start_ns: i64) {
    let _ = metric;
    let dt = clock_ns() - start_ns;
    let dur = if dt > 0 { dt } else { 1 };
    let p = aop_slab();
    if p != 0 {
        let _ = ffi::atomic_add_i64(p + 0, 1);
        ffi::atomic_store_i64(p + 8, dur);
        let _ = ffi::atomic_add_i64(p + 16, dur);
    }
}

fn aop_record_audit(action: const u8[:], start_ns: i64) {
    let dt = clock_ns() - start_ns;
    let dur = if dt > 0 { dt } else { 1 };
    let p = aop_slab();
    if p != 0 {
        let _ = ffi::atomic_add_i64(p + 24, 1);
        ffi::atomic_store_i64(p + 32, dur);
        if ffi::atomic_load_i64(p + 40) != 0 {
            var msg: u8[>..] = [];
            format(msg, "audit_action=", action, " duration_ns=", dur);
            let l = Logger { component: "kboot_audit", min_level: LOG_INFO, json_format: true };
            log_emit(l, LOG_INFO, msg[..], "");
        }
    }
}

decorator Timed(metric: const u8[:]) on async fn {
    wrap {
        let _timed_t0 = clock_ns();
        defer aop_record_timed(metric, _timed_t0);
        return await next();
    }
}

decorator TimedSync(metric: const u8[:]) on fn {
    wrap {
        let _timed_t0 = clock_ns();
        defer aop_record_timed(metric, _timed_t0);
        next()
    }
}

decorator AuditLog(action: const u8[:]) on async fn {
    wrap {
        let _audit_t0 = clock_ns();
        defer aop_record_audit(action, _audit_t0);
        return await next();
    }
}

decorator AuditLogSync(action: const u8[:]) on fn {
    wrap {
        let _audit_t0 = clock_ns();
        defer aop_record_audit(action, _audit_t0);
        next()
    }
}

// ---------------------------------------------------------------------------
// Compile-Time Zero-Reflection Dependency Injection (`@Injectable` / `@Inject`
// / `@Provide` / `@ProvideSync` / `@Override`)
// Formally verified by specs/tla/DiGraphResolution.tla
// ---------------------------------------------------------------------------

decorator Injectable(scope: const u8[:]) on struct;
decorator Inject(token: const u8[:]) on field;
decorator Provide(token: const u8[:]) on async fn;
decorator ProvideSync(token: const u8[:]) on fn;
decorator Override(token: const u8[:]) on fn;

const DI_OK: i32 = 0;
const DI_ERR_NOT_FOUND: i32 = 1;
const DI_ERR_CYCLE: i32 = 2;
const DI_ERR_MAX_DEPTH: i32 = 3;
const DI_ERR_INVALID_SCOPE: i32 = 4;
const DI_MAX_DEPTH: i64 = 16;

// Slab layout (24 x i64 words = 192 bytes):
// [0]=status, [1]=depth, [2]=max_depth_seen, [3]=resolved_count, [4]=overrides_used,
// [5]=closed, [6..21]=active_stack[16] (FNV-1a hashes for cycle detection)
struct DiSession {
    ptr: u64 = 0,
}

fn di_key_hash(key: const u8[:]) -> i64 {
    var h: u64 = 14695981039346656037;
    let prime: u64 = 1099511628211;
    for i in key.len {
        h ^= key[i];
        h *= prime;
    }
    let signed = (h & 0x7FFFFFFFFFFFFFFF) as! i64;
    return if signed == 0 { 1 } else { signed };
}

fn di_valid_scope(scope: const u8[:]) -> bool {
    return scope == "singleton" || scope == "scoped" || scope == "transient";
}

fn di_session_open() -> DiSession {
    let p = ffi::alloc(192);
    if p == 0 { return DiSession { ptr: 0 }; }
    for i in 24 { ffi::atomic_store_i64(p + (i as u64) * 8, 0); }
    return DiSession { ptr: p };
}

fn di_session_close(s: DiSession&) {
    if s.ptr == 0 { return; }
    let p = s.ptr;
    s.ptr = 0;
    ffi::atomic_store_i64(p + 40, 1);
    ffi::free(p);
}

fn dispose(s: DiSession&) {
    di_session_close(s);
}

fn di_session_stats(s: DiSession, status_out: i32&, resolved_out: i64&,
                    overrides_out: i64&, max_depth_out: i64&) {
    if s.ptr == 0 {
        status_out = DI_ERR_NOT_FOUND; resolved_out = 0; overrides_out = 0; max_depth_out = 0;
        return;
    }
    status_out = ffi::atomic_load_i64(s.ptr + 0) as! i32;
    max_depth_out = ffi::atomic_load_i64(s.ptr + 16);
    resolved_out = ffi::atomic_load_i64(s.ptr + 24);
    overrides_out = ffi::atomic_load_i64(s.ptr + 32);
}

fn di_set_status(s: DiSession, st: i32) {
    if s.ptr != 0 && ffi::atomic_load_i64(s.ptr + 0) == DI_OK {
        ffi::atomic_store_i64(s.ptr + 0, st);
    }
}

// Push a resolution key onto the active DFS stack; rejects cycles (`DI_ERR_CYCLE`)
// and depth overflow (`DI_ERR_MAX_DEPTH`).
fn di_push_key(s: DiSession, key: const u8[:]) -> i32 {
    if s.ptr == 0 || ffi::atomic_load_i64(s.ptr + 40) != 0 { return DI_ERR_NOT_FOUND; }
    let kh = di_key_hash(key);
    let d = ffi::atomic_load_i64(s.ptr + 8);
    for i in d {
        if ffi::atomic_load_i64(s.ptr + (6 + (i as u64)) * 8) == kh {
            di_set_status(s, DI_ERR_CYCLE);
            return DI_ERR_CYCLE;
        }
    }
    if d >= DI_MAX_DEPTH {
        di_set_status(s, DI_ERR_MAX_DEPTH);
        return DI_ERR_MAX_DEPTH;
    }
    ffi::atomic_store_i64(s.ptr + (6 + (d as u64)) * 8, kh);
    let nd = d + 1;
    ffi::atomic_store_i64(s.ptr + 8, nd);
    if nd > ffi::atomic_load_i64(s.ptr + 16) {
        ffi::atomic_store_i64(s.ptr + 16, nd);
    }
    return DI_OK;
}

fn di_pop_key(s: DiSession) {
    if s.ptr == 0 { return; }
    let d = ffi::atomic_load_i64(s.ptr + 8);
    if d > 0 {
        let nd = d - 1;
        ffi::atomic_store_i64(s.ptr + (6 + (nd as u64)) * 8, 0);
        ffi::atomic_store_i64(s.ptr + 8, nd);
    }
}

fn di_assign_if_same<Dst, Src>(dst: Dst&, val: Src) -> bool {
    const if same<Dst, Src> {
        dst = val;
        return true;
    }
    let _ = dst; let _ = val;
    return false;
}

async fn di_resolve_injectable<T, Cfg>(cfg: const Cfg&, di: DiSession) -> T, bool {
    var out = default<T>();
    const for <SName, SType, SMeta> in decorated<Injectable, namespace kboot_services> {
        const if same<T, SType> {
            if !di_valid_scope(SMeta.scope) {
                di_set_status(di, DI_ERR_INVALID_SCOPE);
                return out, false;
            }
            if di_push_key(di, SName) != DI_OK { return out, false; }
            defer di_pop_key(di);
            let val, ok = await di_resolve<SType>(cfg, di);
            if ok && di_assign_if_same(out, val) {
                if di.ptr != 0 { let _ = ffi::atomic_add_i64(di.ptr + 24, 1); }
                return out, true;
            }
            return out, false;
        }
    }
    di_set_status(di, DI_ERR_NOT_FOUND);
    return out, false;
}

async fn di_resolve_field<F, Cfg>(cfg: const Cfg&, witness: F, token: const u8[:], di: DiSession) -> F, bool {
    var out = witness;
    if token.len > 0 {
        if di_push_key(di, token) != DI_OK { return out, false; }
        defer di_pop_key(di);
        // 1. Test / environment `@Override` mocks take strict precedence over production providers
        const for <OName, OFactory, OMeta> in decorated<Override, namespace kboot_overrides> {
            let _ = OName;
            if OMeta.token == token {
                let cand = OFactory(cfg);
                if di_assign_if_same(out, cand) {
                    if di.ptr != 0 {
                        let _ = ffi::atomic_add_i64(di.ptr + 24, 1);
                        let _ = ffi::atomic_add_i64(di.ptr + 32, 1);
                    }
                    return out, true;
                }
            }
        }
        // 2. Sync `@ProvideSync` factory in `namespace kboot_providers`
        const for <PName, Factory, PMeta> in decorated<ProvideSync, namespace kboot_providers> {
            let _ = PName;
            if PMeta.token == token {
                let cand = Factory(cfg);
                if di_assign_if_same(out, cand) {
                    if di.ptr != 0 { let _ = ffi::atomic_add_i64(di.ptr + 24, 1); }
                    return out, true;
                }
            }
        }
        // 3. Async-First `@Provide` factory in `namespace kboot_providers`
        const for <PName, Factory, PMeta> in decorated<Provide, namespace kboot_providers> {
            let _ = PName;
            if PMeta.token == token {
                let cand = await Factory(cfg);
                if di_assign_if_same(out, cand) {
                    if di.ptr != 0 { let _ = ffi::atomic_add_i64(di.ptr + 24, 1); }
                    return out, true;
                }
            }
        }
        di_set_status(di, DI_ERR_NOT_FOUND);
        return out, false;
    }
    return await di_resolve_injectable<F>(cfg, di);
}

// Async-First compile-time DI resolution for any `@Injectable` struct (or root `AppCtx` with `@Inject` fields).
async fn di_resolve<T, Cfg>(cfg: const Cfg&, di: DiSession) -> T, bool {
    var out = default<T>();
    const for <FName, A, FMeta> in decorated<Inject, T> {
        let _ = FName;
        let val, ok = await di_resolve_field(cfg, out.A, FMeta.token, di);
        if !ok { return out, false; }
        out.A = val;
    }
    return out, true;
}

// One-line Async-First DI wiring convenience wrapper with RAII `DiSession` cleanup.
async fn di_wire<T, Cfg>(cfg: const Cfg&) -> T, bool {
    using var di = di_session_open();
    return await di_resolve<T>(cfg, di);
}

// Synchronous escape hatch (`*Sync`) for `@Override` + `@ProvideSync` + `@Injectable` graphs.
fn di_resolve_injectable_sync<T, Cfg>(cfg: const Cfg&, di: DiSession) -> T, bool {
    var out = default<T>();
    const for <SName, SType, SMeta> in decorated<Injectable, namespace kboot_services> {
        const if same<T, SType> {
            if !di_valid_scope(SMeta.scope) {
                di_set_status(di, DI_ERR_INVALID_SCOPE);
                return out, false;
            }
            if di_push_key(di, SName) != DI_OK { return out, false; }
            defer di_pop_key(di);
            let val, ok = di_resolve_sync<SType>(cfg, di);
            if ok && di_assign_if_same(out, val) {
                if di.ptr != 0 { let _ = ffi::atomic_add_i64(di.ptr + 24, 1); }
                return out, true;
            }
            return out, false;
        }
    }
    di_set_status(di, DI_ERR_NOT_FOUND);
    return out, false;
}

fn di_resolve_field_sync<F, Cfg>(cfg: const Cfg&, witness: F, token: const u8[:], di: DiSession) -> F, bool {
    var out = witness;
    if token.len > 0 {
        if di_push_key(di, token) != DI_OK { return out, false; }
        defer di_pop_key(di);
        const for <OName, OFactory, OMeta> in decorated<Override, namespace kboot_overrides> {
            let _ = OName;
            if OMeta.token == token {
                let cand = OFactory(cfg);
                if di_assign_if_same(out, cand) {
                    if di.ptr != 0 {
                        let _ = ffi::atomic_add_i64(di.ptr + 24, 1);
                        let _ = ffi::atomic_add_i64(di.ptr + 32, 1);
                    }
                    return out, true;
                }
            }
        }
        const for <PName, Factory, PMeta> in decorated<ProvideSync, namespace kboot_providers> {
            let _ = PName;
            if PMeta.token == token {
                let cand = Factory(cfg);
                if di_assign_if_same(out, cand) {
                    if di.ptr != 0 { let _ = ffi::atomic_add_i64(di.ptr + 24, 1); }
                    return out, true;
                }
            }
        }
        di_set_status(di, DI_ERR_NOT_FOUND);
        return out, false;
    }
    return di_resolve_injectable_sync<F>(cfg, di);
}

fn di_resolve_sync<T, Cfg>(cfg: const Cfg&, di: DiSession) -> T, bool {
    var out = default<T>();
    const for <FName, A, FMeta> in decorated<Inject, T> {
        let _ = FName;
        let val, ok = di_resolve_field_sync(cfg, out.A, FMeta.token, di);
        if !ok { return out, false; }
        out.A = val;
    }
    return out, true;
}

fn di_wire_sync<T, Cfg>(cfg: const Cfg&) -> T, bool {
    using var di = di_session_open();
    return di_resolve_sync<T>(cfg, di);
}

// Compile-time DI graph introspection manifest (zero runtime reflection).
fn di_describe_graph_json(out: u8[>..]&) -> i64 {
    out.clear();
    var total: i64 = 0;
    out.append("{\"services\":[");
    var first_s = true;
    const for <SName, SType, SMeta> in decorated<Injectable, namespace kboot_services> {
        if !first_s { out.push(','); }
        first_s = false;
        format(out, "{\"name\":\"", SName, "\",\"scope\":\"", SMeta.scope, "\"}");
        total += 1;
    }
    out.append("],\"providers\":[");
    var first_p = true;
    const for <PName, Factory, PMeta> in decorated<Provide, namespace kboot_providers> {
        if !first_p { out.push(','); }
        first_p = false;
        format(out, "{\"name\":\"", PName, "\",\"token\":\"", PMeta.token, "\",\"async\":true}");
        total += 1;
    }
    const for <PName, Factory, PMeta> in decorated<ProvideSync, namespace kboot_providers> {
        if !first_p { out.push(','); }
        first_p = false;
        format(out, "{\"name\":\"", PName, "\",\"token\":\"", PMeta.token, "\",\"async\":false}");
        total += 1;
    }
    out.append("],\"overrides\":[");
    var first_o = true;
    const for <OName, OFactory, OMeta> in decorated<Override, namespace kboot_overrides> {
        if !first_o { out.push(','); }
        first_o = false;
        format(out, "{\"name\":\"", OName, "\",\"token\":\"", OMeta.token, "\"}");
        total += 1;
    }
    out.append("]}");
    return total;
}
