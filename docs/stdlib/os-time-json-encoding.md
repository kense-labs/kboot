# K Standard Library · OS, Files, Time, JSON & Encodings

Backend services constantly read configuration files, parse JSON payloads, format RFC 3339 timestamps, handle `SIGTERM`, and encode Base64/Hex/CSV. This chapter summarizes the exact K standard library APIs (`os`, `time`, `json`, `base64`, `hex`, `csv`, `binary`, `regex`) used throughout KBoot applications.

---

## 1. `os` — Files, Atomic Writes, Clocks, Env & Graceful Signals (`import os;`)

Most `os` functions are available both globally and under `os::` aliases (e.g. `os::read_file`, `os::wait_cancel_async`):

### Files, Directories & Scoped Streaming
```k
// Whole-file & atomic writes (write temp + rename: either old file or complete new file)
var buf: u8[>..] = [];
let ok_r = read_file("config.env", buf);
let ok_w = write_file_atomic("state.json", buf[..]);    // Crash-safe atomic replacement!
let _    = sync_file("state.json");                     // fsync / F_FULLFSYNC / FlushFileBuffers

// Directories & temp dirs
make_dir_all("data/backups");                           // mkdir -p
var tmp: u8[>..] = [];
create_temp_dir("kboot_", tmp);
remove_dir_all(tmp[..]);                                // Iterative delete, never follows symlinks

// Bounded streaming file reader (closes automatically on scope exit!)
let ok = with_read_file("large.log") { read =>
    var chunk: u8[>..] = [];
    loop {
        let n = read(chunk);                            // Up to 64 KiB per call; 0 = EOF, -1 = error
        if n <= 0 { break; }
        process(chunk[..]);
        chunk.clear();
    }
};

// Async non-blocking file I/O & child processes
let ok_a = await read_file_async("payload.json", buf);
let rc   = await spawn_async("ls -la", "out.log", "err.log", 5000);
```

### Environment, Monotonic Clocks, CSPRNG & Signals
```k
// Environment variables & CLI arguments
var port_str: u8[>..] = [];
if env("PORT", port_str) { ... }
let argv = args();                                      // argv[0] = program path

// Wall clock vs monotonic clock (use clock_ns() for latencies/timeouts!)
let wall_ns = time_ns();                                // Unix epoch nanoseconds
let mono_ns = clock_ns();                               // Monotonic nanoseconds (immune to NTP jumps)
let _ = await delay_ms(100);                            // Cancellable async timer (0=ok, -1=cancelled)

// OS cryptographic randomness (arc4random_buf / getrandom / BCryptGenRandom)
var secret: u8[32] = [0; 32];
let ok_rng = random_bytes(secret[..]);

// POSIX SIGINT/SIGTERM cancellation & SIGHUP hot-reload
install_cancel_handlers();
if is_cancelled() { ... }                               // Flips true on SIGINT/SIGTERM
if reload_requested() { clear_reload(); reload(); }     // Flips true on SIGHUP
// Zero-poll async signal wait (composable with tasks::select2!):
let _ = await wait_cancel_async();
```

---

## 2. `time` — Pure-K UTC Calendar & RFC 3339 (`import time;`)

Zero external timezone database dependency, full 64-bit year range (`1970–2100+`):

```k
import time;

let now_sec = time::now_unix();
let dt = time::utc_datetime();                          // UtcDateTime { year, month, day, hour, minute, second, weekday, nano }

var iso: u8[>..] = [];
let _ = time::format_rfc3339(now_sec, iso);             // "2026-12-21T14:30:00Z"

var parsed_sec: i64 = 0;
let ok = time::parse_rfc3339("2026-12-21T22:30:00+08:00", parsed_sec);
```

---

## 3. `json` — Three Zero-Dependency Ways to Read & Write JSON (`import json;`)

`import json;` offers three styles depending on your speed/flexibility needs:

### Style A: Zero-Alloc Streaming Writer (Fastest for Responses)
```k
import json;

var out: u8[>..] = [];
out.push('{');
json::format_key(out, "id");    json::format_string(out, order.id[..]);
out.push(',');
json::format_key(out, "cents"); json::format_int(out, order.amount_cents);
out.push('}');
```

### Style B: Zero-Tree Streaming `json::reader` (Used Inside KBoot Auth & Validation)
No intermediate DOM allocation; sticky error state checked once via `json::finish(r)`:
```k
var r = json::reader(body_bytes);
var scratch: u8[>..] = [];
var amount: i64 = 0;
var email: u8[..127] = "";

json::each_member(r) { key =>
    if key == "amountCents" { amount = json::read_int(r); }
    else if key == "email"  { email = kboot_ddd::clip(json::read_string(r, scratch), 127); }
    else                    { json::skip(r); }
};
if !json::finish(r) { return kboot_ddd::err_validation("json", json::message(r)); }
```

### Style C: Document Tree (`json::parse` — Great for Dynamic Webhooks & Tests)
```k
var doc: json::Node[>..] = [];
var decoded: u8[>..] = [];
let root, err = json::parse(text, doc, decoded);
guard root else { return; }
let status, ok = json::as_string(json::member(root, "status"));
```

---

## 4. `base64`, `hex`, `csv`, `binary` & `regex`

| Module | Import & Key APIs | Highlights |
| :--- | :--- | :--- |
| **`base64`** | `base64::encode(out, src)`, `decode(out, src)`, `encode_url(out, src, padded = false)`, `decode_url(out, src)` | All 4 functions are `simd fn` (AVX2/NEON vectorized); `encode_url` matches JWT/JWK RFC 4648 §5 |
| **`hex`** | `hex::encode(out, src)`, `hex::decode(out, src)` | Lowercase SIMD encode; case-insensitive decode leaving `out` unchanged on error |
| **`csv`** | `csv::each_record(text, sep = ',') { fields => ... }`, `csv::format_field(out, s)` | Zero-copy RFC 4180 streaming over fields; handles quoted newlines and escaped `""` |
| **`binary`** | Big/little-endian readers & writers (`u16`, `u32`, `u64`, `i64`, `f64`) | SMT-verified bounds-checked wire codecs (used in PG v3 / WebSocket / DNS framing) |
| **`regex`** | `import regex;` | Linear-time pre-filtered with SIMD `find_pair` (for validation in KBoot, prefer `kboot-validation`'s 128B LUT) |

---

Next: **[K Stdlib 3 · Async Concurrency, Net, Crypto, TLS 1.3 & FFI →](async-net-crypto-ffi.md)**
