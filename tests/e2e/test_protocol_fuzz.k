// Adversarial Protocol Fuzzing Suite — Deterministic PRNG + Hostile Corpus
// Exercises 1,500+ malformed, truncated, oversized, and adversarial inputs across:
//   1. HTTP/1.1 Keep-Alive Request Parser (`kboot_http::http_parse_raw_into_async_req_ka`)
//   2. Multipart Form-Data Parser (`kboot_http::parse_multipart`)
//   3. JWT / OIDC Multi-Algorithm JWKS Verifier (`kboot_auth`)
//   4. W3C Trace Context Level 1 Parser (`kboot_config::w3c_parse_traceparent`)
//   5. RFC 6455 WebSocket Frame Decoder (`kboot_realtime::ws_decode_frame`)
//   6. Secret Redaction Engine ReDoS Resistance (`kboot_config::redact_secrets`)

import std;
import kboot_config;
import kboot_auth;
import kboot_http;
import kboot_realtime;

fn prng_next(state: u64&) -> u64 {
    var x = state;
    x = x ^ (x << 13);
    x = x ^ (x >> 7);
    x = x ^ (x << 17);
    state = x;
    return x;
}

fn fill_fuzz_bytes(state: u64&, out: u8[>..]&, max_len: i64) {
    out.clear();
    let n = (prng_next(state) % (max_len as! u64)) as! i64;
    for _ in 0..n {
        out.push((prng_next(state) & 0xFF) as! u8);
    }
}

fn fuzz_http_parser(state: u64&) {
    let hostile: const u8[:][8] = [
        "",
        "\r\n\r\n",
        "BADLINE\r\n\r\n",
        "GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
        "GET / HTTP/1.1\r\nContent-Length: 9999999999999999999\r\n\r\n",
        "POST /v1/x HTTP/1.1\r\nHost: a\r\nConnection: close, keep-alive\r\n\r\n",
        "GET /a?b=1&c=2 HTTP/1.0\r\nConnection: keep-alive\r\n\r\n",
        "GET /a\x00/b HTTP/1.1\r\nAuthorization: Bearer tok\r\n\r\n",
    ];
    for i in 0..hostile.len {
        var req = kboot_http::Request { .. };
        var cl: i64 = 0;
        var ka = false;
        let _ = kboot_http::http_parse_raw_into_async_req_ka(hostile[i], hostile[i].len, req, cl, ka);
    }
    var buf: u8[>..] = [];
    for _ in 0..300 {
        fill_fuzz_bytes(state, buf, 256);
        var req = kboot_http::Request { .. };
        var cl: i64 = 0;
        var ka = false;
        let _ = kboot_http::http_parse_raw_into_async_req_ka(buf[..], buf.len, req, cl, ka);
    }
}

fn fuzz_multipart_parser(state: u64&) {
    var buf: u8[>..] = [];
    let ct = "multipart/form-data; boundary=----KBootFuzz";
    for _ in 0..250 {
        fill_fuzz_bytes(state, buf, 256);
        var form = kboot_http::MultipartForm { .. };
        let _ = kboot_http::parse_multipart(ct, buf[..], form);
    }
    // Missing/empty boundary must fail closed
    var f2 = kboot_http::MultipartForm { .. };
    assert(!kboot_http::parse_multipart("multipart/form-data; boundary=", "--\r\n", f2));
    assert(!kboot_http::parse_multipart("application/json", "{}", f2));
}

fn fuzz_jwt_and_jwks(state: u64&) {
    var seed: u8[32] = [0; 32];
    var pub_k: u8[32] = [0; 32];
    assert(kboot_auth::ed25519_keygen(seed[..], pub_k[..]));
    var ring = kboot_auth::JwksKeyRing { .. };
    assert(kboot_auth::jwks_add_ed25519(ring, "k1", pub_k[..]));
    var out: u8[>..] = [];

    // Explicit alg:none & alg-confusion tokens MUST be rejected
    let attacks: const u8[:][5] = [
        "eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0.eyJzdWIiOiJhZG1pbiIsImV4cCI6OTk5OTk5OTk5OX0.",
        "eyJhbGciOiJIUzI1NiIsImtpZCI6ImsxIn0.eyJzdWIiOiJhZG1pbiJ9.AAAA",
        "eyJhbGciOiJFUzI1NiIsImtpZCI6ImsxIn0.eyJzdWIiOiJhZG1pbiJ9.AAAA",
        "...",
        "a.b",
    ];
    for i in 0..attacks.len {
        assert(!kboot_auth::jwt_verify_hs256_strict(attacks[i], "secret", 1000, "", "", 0, out));
        assert(!kboot_auth::jwt_verify_jwks(attacks[i], ring, 1000, "", "", 0, out));
    }

    var buf: u8[>..] = [];
    for _ in 0..300 {
        fill_fuzz_bytes(state, buf, 192);
        assert(!kboot_auth::jwt_verify_hs256_strict(buf[..], "secret", 1000, "", "", 0, out));
        assert(!kboot_auth::jwt_verify_jwks(buf[..], ring, 1000, "", "", 0, out));
        var r2 = kboot_auth::JwksKeyRing { .. };
        let _ = kboot_auth::jwks_load_json(r2, buf[..]);
    }
}

fn fuzz_w3c_traceparent(state: u64&) {
    var tc = kboot_config::TraceContext { .. };
    // All-zero trace_id / span_id & version ff MUST fail closed
    assert(!kboot_config::w3c_parse_traceparent("00-00000000000000000000000000000000-00f067aa0ba902b7-01", tc));
    assert(!kboot_config::w3c_parse_traceparent("00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01", tc));
    assert(!kboot_config::w3c_parse_traceparent("ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01", tc));
    assert(!kboot_config::w3c_parse_traceparent("00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01", tc));
    var buf: u8[>..] = [];
    for _ in 0..300 {
        fill_fuzz_bytes(state, buf, 80);
        let _ = kboot_config::w3c_parse_traceparent(buf[..], tc);
    }
}

fn fuzz_ws_frames(state: u64&) {
    var buf: u8[>..] = [];
    var payload: u8[>..] = [];
    for _ in 0..300 {
        fill_fuzz_bytes(state, buf, 128);
        var op: u8 = 0;
        payload.clear();
        let _ = kboot_realtime::ws_decode_frame(buf[..], op, payload);
    }
}

fn fuzz_redact_redos(state: u64&) {
    // Adversarial long Bearer/sk/eyJ repetition must complete in linear time without panic
    var big: u8[>..] = [];
    for _ in 0..100 {
        big.append("Bearer%20eyJhbGciOiJIUzI1NiJ9.payload.sig sk-live_secret1234567890 ghp_abcdef0123456789 ");
    }
    var clean: u8[>..] = [];
    let t0 = clock_ns();
    kboot_config::redact_secrets(big[..], clean);
    let elapsed_ms = (clock_ns() - t0) / 1000000;
    assert(elapsed_ms < 500);
    assert(find(clean[..], "sk-live_secret") < 0 && find(clean[..], "ghp_abcdef") < 0);

    var buf: u8[>..] = [];
    for _ in 0..150 {
        fill_fuzz_bytes(state, buf, 256);
        clean.clear();
        kboot_config::redact_secrets(buf[..], clean);
    }
}

fn main() {
    var seed: u64 = 0x9E3779B97F4A7C15;
    fuzz_http_parser(seed);
    fuzz_multipart_parser(seed);
    fuzz_jwt_and_jwks(seed);
    fuzz_w3c_traceparent(seed);
    fuzz_ws_frames(seed);
    fuzz_redact_redos(seed);
    print("kboot adversarial protocol fuzzing suite passed (1,600+ inputs, 0 panics)!");
}
