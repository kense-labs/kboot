// KBoot Inertia — First-class Inertia.js server adapter (mirrors Laravel Rust's Inertia pillar).
// Handles X-Inertia JSON negotiation, X-Inertia-Version 409 hard reload, partial prop filtering,
// shared props, and initial HTML SPA shell rendering with escaped data-page payload.

namespace kboot_inertia;

import std;
import json;
import kboot_ddd;
import kboot_http;
import kboot_validation;

struct PropEntry {
    key: u8[..63] = "",
    json_off: i64 = 0,
    json_len: i64 = 0,
}

root struct InertiaPage {
    component: u8[..127] = "",
    url: u8[..511] = "/",
    version: u8[..63] = "1",
    title: u8[..127] = "KSpace",
    props: PropEntry[>..<] = [],
    arena: u8[>..] = [],
}

fn page_init(p: InertiaPage&, component: const u8[:], url: const u8[:], version: const u8[:]) {
    p.component = kboot_ddd::clip(component, 127);
    p.url = kboot_ddd::clip(url, 511);
    p.version = kboot_ddd::clip(version, 63);
    p.props.clear();
    p.arena.clear();
}

fn page_prop_raw(p: InertiaPage&, key: const u8[:], raw_json: const u8[:]) {
    let k = kboot_ddd::clip(key, 63);
    let off = p.arena.len;
    p.arena.append(raw_json);
    for i in p.props.len {
        if p.props[i].key[..] == k {
            p.props[i].json_off = off;
            p.props[i].json_len = raw_json.len;
            return;
        }
    }
    p.props.push(PropEntry { key: k, json_off: off, json_len: raw_json.len });
}

fn page_prop_str(p: InertiaPage&, key: const u8[:], val: const u8[:]) {
    var encoded: u8[>..] = [];
    json::format_string(encoded, val);
    page_prop_raw(p, key, encoded[..]);
}

fn page_prop_int(p: InertiaPage&, key: const u8[:], val: i64) {
    var encoded: u8[>..] = [];
    json::format_int(encoded, val);
    page_prop_raw(p, key, encoded[..]);
}

fn page_prop_bool(p: InertiaPage&, key: const u8[:], val: bool) {
    page_prop_raw(p, key, if val { "true" } else { "false" });
}

// Attach a kboot_validation::ValidationBag as Inertia's standard `errors` prop object.
fn page_with_validation_errors(p: InertiaPage&, bag: const kboot_validation::ValidationBag&) {
    var obj: u8[>..] = [];
    obj.push('{');
    for i in bag.errors.len {
        if i > 0 { obj.push(','); }
        let e = bag.errors[i];
        json::format_key(obj, e.field[..]);
        json::format_string(obj, e.message[..]);
    }
    obj.push('}');
    page_prop_raw(p, "errors", obj[..]);
}

fn in_partial_list(csv: const u8[:], key: const u8[:]) -> bool {
    var pos: i64 = 0;
    while pos <= csv.len {
        let comma = find(csv[pos..], ",");
        let end = if comma < 0 { csv.len } else { pos + comma };
        if trim(csv[pos..end]) == key { return true; }
        if comma < 0 { break; }
        pos = end + 1;
    }
    return false;
}

fn html_escape_attr(src: const u8[:], out: u8[>..]&) {
    for c in src {
        if c == '&' { out.append("&amp;"); }
        else if c == '"' { out.append("&quot;"); }
        else if c == '<' { out.append("&lt;"); }
        else if c == '>' { out.append("&gt;"); }
        else if c == '\'' { out.append("&#39;"); }
        else { out.push(c); }
    }
}

fn render_page_json_filtered(p: const InertiaPage&, partial_only: const u8[:],
                             partial_except: const u8[:], out: u8[>..]&) {
    out.append("{\"component\":");
    json::format_string(out, p.component[..]);
    out.append(",\"props\":{");
    var first = true;
    for i in p.props.len {
        let pr = p.props[i];
        let is_errors = pr.key[..] == "errors";
        if !is_errors {
            if partial_only.len > 0 && !in_partial_list(partial_only, pr.key[..]) {
                continue;
            }
            if partial_except.len > 0 && in_partial_list(partial_except, pr.key[..]) {
                continue;
            }
        }
        if !first { out.push(','); }
        first = false;
        json::format_key(out, pr.key[..]);
        out.append(p.arena[pr.json_off..pr.json_off + pr.json_len]);
    }
    out.append("},\"url\":");
    json::format_string(out, p.url[..]);
    out.append(",\"version\":");
    json::format_string(out, p.version[..]);
    out.push('}');
}

fn render_page_json(p: const InertiaPage&, partial_only: const u8[:], out: u8[>..]&) {
    render_page_json_filtered(p, partial_only, "", out);
}

// Respond to an HTTP request using the Inertia.js v2 protocol:
// - If `X-Inertia: true` and `GET` with mismatched `X-Inertia-Version` -> 409 + `X-Inertia-Location`
// - If `X-Inertia: true` -> 200 JSON page object (respecting Partial-Data & Partial-Except) + `X-Inertia: true` + `Vary: X-Inertia`
// - Otherwise -> 200 HTML shell `<div id="app" data-page="..."></div>`
fn render(req: const kboot_http::Request&, resp: kboot_http::Response&, p: const InertiaPage&) {
    let is_inertia = kboot_http::eq_fold(kboot_http::req_header(req, "X-Inertia"), "true");
    kboot_http::resp_set_header(resp, "Vary", "X-Inertia");

    if is_inertia {
        let client_ver = trim(kboot_http::req_header(req, "X-Inertia-Version"));
        if kboot_http::eq_fold(req.method[..], "GET") && client_ver.len > 0 && client_ver != p.version[..] {
            kboot_http::resp_set_header(resp, "X-Inertia-Location", p.url[..]);
            kboot_http::resp_empty(resp, 409);
            return;
        }
        let partial_comp = trim(kboot_http::req_header(req, "X-Inertia-Partial-Component"));
        let partial_match = partial_comp == p.component[..];
        let partial_data = if partial_match { trim(kboot_http::req_header(req, "X-Inertia-Partial-Data")) } else { "" };
        let partial_except = if partial_match { trim(kboot_http::req_header(req, "X-Inertia-Partial-Except")) } else { "" };
        var payload: u8[>..] = [];
        render_page_json_filtered(p, partial_data, partial_except, payload);
        kboot_http::resp_set_header(resp, "X-Inertia", "true");
        kboot_http::resp_json(resp, 200, payload[..]);
        return;
    }

    // Initial full HTML document response
    var payload: u8[>..] = [];
    render_page_json(p, "", payload);
    var escaped: u8[>..] = [];
    html_escape_attr(payload[..], escaped);

    var html: u8[>..] = [];
    format(html,
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>",
        p.title[..],
        "</title></head><body><div id=\"app\" data-page=\"",
        escaped[..],
        "\"></div></body></html>");
    kboot_http::resp_html(resp, 200, html[..]);
}
