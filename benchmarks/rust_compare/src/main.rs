use axum::{
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    routing::{get, post},
    Router,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use ring::{digest, hmac, pbkdf2};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use std::cell::RefCell;
use std::collections::HashMap;
use std::hash::{BuildHasher, Hasher};
use std::num::NonZeroU32;
use std::sync::Arc;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

// Fast non-cryptographic FNV-1a hasher (gives Rust its absolute best HashMap speed vs SipHash!)
#[derive(Default)]
struct FnvHasher(u64);
impl Hasher for FnvHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = if self.0 == 0 { 0xcbf29ce484222325 } else { self.0 };
        for &b in bytes {
            h ^= b as u64;
            h = h.wrapping_mul(0x100000001b3);
        }
        self.0 = h;
    }
}
#[derive(Default, Clone)]
struct FnvBuildHasher;
impl BuildHasher for FnvBuildHasher {
    type Hasher = FnvHasher;
    #[inline]
    fn build_hasher(&self) -> FnvHasher {
        FnvHasher(0xcbf29ce484222325)
    }
}

#[derive(Serialize, Deserialize, Debug, Clone)]
struct BenchInput {
    email: String,
    slug: String,
    webhook: String,
    quota: i64,
}

#[derive(Serialize)]
struct ItemRow {
    id: i64,
    slug: String,
    name: String,
}

#[derive(Serialize)]
struct BenchItemRow {
    id: i64,
    slug: String,
    name: String,
    score: i64,
}

#[derive(Serialize)]
struct OrderResp {
    ok: bool,
    item_id: i64,
    slug: String,
    quota: i64,
}

const JWT_SECRET: &[u8] = b"kboot-benchmark-jwt-secret-key-2026";
const JWT_HDR_B64: &str = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9";

// Zero-mutex thread-local SQLite connection for maximum Rust multi-core HTTP throughput!
thread_local! {
    static TL_DB: RefCell<Connection> = RefCell::new(init_server_db());
}

fn init_server_db() -> Connection {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch("CREATE TABLE items (id INTEGER PRIMARY KEY, slug TEXT, name TEXT);")
        .unwrap();
    let tx = conn.unchecked_transaction().unwrap();
    for i in 1..=100i64 {
        tx.execute(
            "INSERT INTO items (id, slug, name) VALUES (?, ?, ?)",
            params![i, format!("item-{i}"), format!("Item {i}")],
        )
        .unwrap();
    }
    tx.commit().unwrap();
    conn
}

#[inline]
fn validate_struct(inp: &BenchInput) -> bool {
    if inp.email.is_empty() || !inp.email.contains('@') || !inp.email.contains('.') {
        return false;
    }
    if inp.slug.is_empty()
        || !inp
            .slug
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return false;
    }
    if !(inp.webhook.starts_with("https://") || inp.webhook.starts_with("http://"))
        || inp.webhook.contains("127.0.0.1")
        || inp.webhook.contains("localhost")
    {
        return false;
    }
    (1..=1000).contains(&inp.quota)
}

fn verify_hs256_jwt(key: &hmac::Key, token: &str) -> bool {
    let bytes = token.as_bytes();
    let mut dots = [0usize; 2];
    let mut found = 0;
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'.' {
            if found < 2 {
                dots[found] = i;
            }
            found += 1;
        }
    }
    if found != 2 {
        return false;
    }
    let mut sig_bytes = [0u8; 64];
    let Ok(slen) = URL_SAFE_NO_PAD.decode_slice(&bytes[dots[1] + 1..], &mut sig_bytes) else {
        return false;
    };
    hmac::verify(key, &bytes[..dots[1]], &sig_bytes[..slen]).is_ok()
}

fn print_metric(name: &str, ops: u64, elapsed_ns: u128, unit: &str) {
    let ms = elapsed_ns / 1_000_000;
    let us = elapsed_ns / 1_000;
    let rate = if elapsed_ns > 0 {
        (ops as u128 * 1_000_000_000) / elapsed_ns
    } else {
        0
    };
    println!("BENCH {name}: ops={ops} elapsed_ms={ms} elapsed_us={us} rate={rate} {unit}");
}

async fn ping_handler() -> impl IntoResponse {
    (
        StatusCode::OK,
        [("content-type", "application/json; charset=utf-8")],
        r#"{"ok":true}"#,
    )
}

async fn db_item_handler(Path(id): Path<i64>) -> impl IntoResponse {
    let out = TL_DB.with(|cell| {
        let conn = cell.borrow();
        let mut stmt = conn
            .prepare_cached("SELECT id, slug, name FROM items WHERE id = ? LIMIT 1")
            .unwrap();
        stmt.query_row(params![id], |row| {
            Ok(ItemRow {
                id: row.get(0)?,
                slug: row.get(1)?,
                name: row.get(2)?,
            })
        })
        .ok()
        .map(|item| serde_json::to_string(&item).unwrap())
    });
    match out {
        Some(body) => (
            StatusCode::OK,
            [("content-type", "application/json; charset=utf-8")],
            body,
        ),
        None => (
            StatusCode::NOT_FOUND,
            [("content-type", "application/json; charset=utf-8")],
            r#"{"error":"not_found"}"#.to_string(),
        ),
    }
}

async fn db_items_100_handler() -> impl IntoResponse {
    let body = TL_DB.with(|cell| {
        let conn = cell.borrow();
        let mut stmt = conn
            .prepare_cached("SELECT id, slug, name FROM items ORDER BY id ASC LIMIT 100")
            .unwrap();
        let rows: Vec<ItemRow> = stmt
            .query_map([], |row| {
                Ok(ItemRow {
                    id: row.get(0)?,
                    slug: row.get(1)?,
                    name: row.get(2)?,
                })
            })
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        serde_json::to_string(&rows).unwrap()
    });
    (
        StatusCode::OK,
        [("content-type", "application/json; charset=utf-8")],
        body,
    )
}

async fn post_orders_handler(
    State(hmac_key): State<Arc<hmac::Key>>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> impl IntoResponse {
    let auth = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let tok = auth.strip_prefix("Bearer ").unwrap_or("");
    if tok.is_empty() || !verify_hs256_jwt(&hmac_key, tok) {
        return (
            StatusCode::UNAUTHORIZED,
            [("content-type", "application/json; charset=utf-8")],
            r#"{"error":"unauthorized"}"#.to_string(),
        );
    }
    let Ok(inp) = serde_json::from_slice::<BenchInput>(&body) else {
        return (
            StatusCode::BAD_REQUEST,
            [("content-type", "application/json; charset=utf-8")],
            r#"{"error":"bad_json"}"#.to_string(),
        );
    };
    if !validate_struct(&inp) {
        return (
            StatusCode::UNPROCESSABLE_ENTITY,
            [("content-type", "application/json; charset=utf-8")],
            r#"{"error":"validation"}"#.to_string(),
        );
    }
    let item_id = (inp.quota % 100).max(1);
    let out = TL_DB.with(|cell| {
        let conn = cell.borrow();
        let mut stmt = conn
            .prepare_cached("SELECT id, slug, name FROM items WHERE id = ? LIMIT 1")
            .unwrap();
        let slug: String = stmt
            .query_row(params![item_id], |r| r.get(1))
            .unwrap_or_default();
        serde_json::to_string(&OrderResp {
            ok: true,
            item_id,
            slug,
            quota: inp.quota,
        })
        .unwrap()
    });
    (
        StatusCode::OK,
        [("content-type", "application/json; charset=utf-8")],
        out,
    )
}

fn run_server(port: u16, threads: usize) {
    let hmac_key = Arc::new(hmac::Key::new(hmac::HMAC_SHA256, JWT_SECRET));
    let rt = if threads <= 1 {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    } else {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(threads)
            .enable_all()
            .build()
            .unwrap()
    };

    rt.block_on(async move {
        let app = Router::new()
            .route("/ping", get(ping_handler))
            .route("/db/items", get(db_items_100_handler))
            .route("/db/items/{id}", get(db_item_handler))
            .route("/api/orders", post(post_orders_handler))
            .with_state(hmac_key);
        let listener = tokio::net::TcpListener::bind(format!("127.0.0.1:{port}"))
            .await
            .unwrap();
        eprintln!("rust-axum listening on http://127.0.0.1:{port} (threads={threads}, tl_db=true)");
        axum::serve(listener, app).await.unwrap();
    });
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() >= 3 && args[1] == "--serve" {
        let port: u16 = args[2].parse().unwrap();
        let threads: usize = if args.len() >= 5 && args[3] == "--threads" {
            args[4].parse().unwrap_or(1)
        } else {
            1
        };
        run_server(port, threads);
        return;
    }

    // 1. SHA-256 4KB throughput (2000 x 4096 bytes = 8 MB) via ring ARMv8 Crypto
    let payload4k: Vec<u8> = (0..4096).map(|i| ((i * 31 + 7) & 0xFF) as u8).collect();
    let mut acc: u64 = 0;
    let t0 = Instant::now();
    for _ in 0..2000 {
        let d = digest::digest(&digest::SHA256, &payload4k);
        acc = acc.wrapping_add(d.as_ref()[0] as u64);
    }
    print_metric("sha256_4kb", 2000 * 4096, t0.elapsed().as_nanos(), "B/s");

    // 2. SHA-256 64KB streaming throughput (256 x 65536 bytes = 16 MB)
    let payload64k: Vec<u8> = (0..65536).map(|i| ((i * 17 + 3) & 0xFF) as u8).collect();
    let t0b = Instant::now();
    for _ in 0..256 {
        let d = digest::digest(&digest::SHA256, &payload64k);
        acc = acc.wrapping_add(d.as_ref()[0] as u64);
    }
    print_metric("sha256_64kb", 256 * 65536, t0b.elapsed().as_nanos(), "B/s");

    // 3. PBKDF2-HMAC-SHA256 (5000 iterations) via ring
    let mut dk = [0u8; 32];
    let t1 = Instant::now();
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(5000).unwrap(),
        b"kboot-salt-0123456789",
        b"correct-horse-battery-staple",
        &mut dk,
    );
    acc = acc.wrapping_add(dk[0] as u64);
    print_metric("pbkdf2_5k", 5000, t1.elapsed().as_nanos(), "iter/s");

    // 4. HS256 JWT Sign + Verify (10,000 roundtrips) via ring + base64
    let key = hmac::Key::new(hmac::HMAC_SHA256, JWT_SECRET);
    let claims_in = br#"{"sub":"usr_01","email":"roy@kense.ai","role":"owner","exp":4000000000}"#;
    let mut tok = String::with_capacity(256);
    let mut dec = Vec::with_capacity(128);
    let t2 = Instant::now();
    for _ in 0..10000 {
        tok.clear();
        tok.push_str(JWT_HDR_B64);
        tok.push('.');
        URL_SAFE_NO_PAD.encode_string(claims_in, &mut tok);
        let sig = hmac::sign(&key, tok.as_bytes());
        let split_at = tok.len();
        tok.push('.');
        URL_SAFE_NO_PAD.encode_string(sig.as_ref(), &mut tok);

        let signing_input = &tok.as_bytes()[..split_at];
        let sig_b64 = &tok.as_bytes()[split_at + 1..];
        let mut sig_bytes = [0u8; 64];
        let slen = URL_SAFE_NO_PAD.decode_slice(sig_b64, &mut sig_bytes).unwrap();
        hmac::verify(&key, signing_input, &sig_bytes[..slen]).unwrap();
        dec.clear();
        URL_SAFE_NO_PAD
            .decode_vec(&tok.as_bytes()[JWT_HDR_B64.len() + 1..split_at], &mut dec)
            .unwrap();
        acc = acc.wrapping_add(dec.len() as u64);
    }
    print_metric("jwt_sign_verify", 10000, t2.elapsed().as_nanos(), "ops/s");

    // 5. Struct validation (50,000 ops)
    let inp = BenchInput {
        email: "roy@kense.ai".into(),
        slug: "kspace-workspace-01".into(),
        webhook: "https://api.kense.ai/hooks/events".into(),
        quota: 250,
    };
    let t3 = Instant::now();
    for _ in 0..50000 {
        assert!(validate_struct(std::hint::black_box(&inp)));
    }
    print_metric("validate_struct", 50000, t3.elapsed().as_nanos(), "ops/s");

    // 6. Single parameterized route match via matchit 0.8 (100,000 ops)
    let mut router = matchit::Router::new();
    router
        .insert("/v1/workspaces/{ws}/channels/{ch}/messages/{id}", 1usize)
        .unwrap();
    let path = "/v1/workspaces/ws_alpha_01/channels/general/messages/msg_9981";
    let mut matched = 0u64;
    let t4 = Instant::now();
    for _ in 0..100000 {
        let m = router.at(std::hint::black_box(path)).unwrap();
        matched += *m.value as u64 + m.params.get("id").unwrap().len() as u64;
    }
    assert!(matched > 0);
    print_metric("match_route_param", 100000, t4.elapsed().as_nanos(), "ops/s");

    // 7. 20-route API table dispatch via matchit 0.8 (100,000 lookups across 4 representative paths)
    let mut rt20 = matchit::Router::new();
    let routes20 = [
        "/health", "/ready", "/metrics", "/openapi.json", "/v1/auth/login",
        "/v1/auth/refresh", "/v1/users", "/v1/users/{id}", "/v1/users/{id}/sessions",
        "/v1/orgs/{org}/members", "/v1/orgs/{org}/members/{uid}", "/v1/orgs/{org}/billing",
        "/v1/workspaces/{ws}", "/v1/workspaces/{ws}/settings", "/v1/workspaces/{ws}/agents",
        "/v1/workspaces/{ws}/agents/{aid}", "/v1/workspaces/{ws}/channels",
        "/v1/workspaces/{ws}/channels/{ch}/messages",
        "/v1/workspaces/{ws}/channels/{ch}/messages/{id}",
        "/v1/orders/{oid}/items/{iid}",
    ];
    for (idx, r) in routes20.iter().enumerate() {
        rt20.insert(*r, idx as i32).unwrap();
    }
    let probes = [
        "/health",
        "/v1/users/usr_42",
        "/v1/orgs/kense/members/u_9",
        "/v1/workspaces/ws_alpha_01/channels/general/messages/msg_9981",
    ];
    let t4b = Instant::now();
    for i in 0..100000usize {
        let p = probes[i & 3];
        let m = rt20.at(std::hint::black_box(p)).unwrap();
        acc = acc.wrapping_add(*m.value as u64);
    }
    print_metric("match_route_20_table", 100000, t4b.elapsed().as_nanos(), "ops/s");

    // 8. Raw HTTP/1.1 Request Head Parsing via httparse 1.10 (100,000 parses)
    let raw_http = b"POST /api/orders?dry_run=0 HTTP/1.1\r\nHost: api.kense.ai\r\nUser-Agent: kbench/1.0\r\nAccept: application/json\r\nContent-Type: application/json\r\nAuthorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c3JfMDEifQ.sig1234567890123456789012345678901234567890123\r\nX-Trace-Id: trc_9988776655\r\nOrigin: https://app.kense.ai\r\nContent-Length: 96\r\nConnection: keep-alive\r\n\r\n";
    let t4c = Instant::now();
    for _ in 0..100000 {
        let mut hdrs = [httparse::EMPTY_HEADER; 16];
        let mut req = httparse::Request::new(&mut hdrs);
        let status = req.parse(std::hint::black_box(raw_http)).unwrap();
        acc = acc.wrapping_add(status.unwrap() as u64 + req.headers.len() as u64);
    }
    print_metric("http_req_parse", 100000, t4c.elapsed().as_nanos(), "ops/s");

    // 9. SQLite3 prepare_cached SELECT + serde_json (20,000 queries)
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch(
        "CREATE TABLE bench_items (id INTEGER PRIMARY KEY, slug TEXT, name TEXT, score INTEGER);",
    )
    .unwrap();
    let tx = conn.unchecked_transaction().unwrap();
    for i in 1..=100i64 {
        tx.execute(
            "INSERT INTO bench_items (id, slug, name, score) VALUES (?, ?, ?, ?)",
            params![i, format!("slug-{i}"), format!("Benchmark Item {i}"), i * 10],
        )
        .unwrap();
    }
    tx.commit().unwrap();

    let t5 = Instant::now();
    for i in 0..20000i64 {
        let mut st = conn
            .prepare_cached("SELECT id, slug, name, score FROM bench_items WHERE id = ? LIMIT 1")
            .unwrap();
        let row = st
            .query_row(params![(i % 100) + 1], |r| {
                Ok(BenchItemRow {
                    id: r.get(0)?,
                    slug: r.get(1)?,
                    name: r.get(2)?,
                    score: r.get(3)?,
                })
            })
            .unwrap();
        let s = serde_json::to_string(&row).unwrap();
        acc = acc.wrapping_add(s.len() as u64);
    }
    print_metric("sqlite_select_json", 20000, t5.elapsed().as_nanos(), "qps");

    // 10. Large 100-row SQLite SELECT + JSON Array Serialization (2,000 queries)
    let t5b = Instant::now();
    for _ in 0..2000 {
        let mut st = conn
            .prepare_cached("SELECT id, slug, name, score FROM bench_items ORDER BY id ASC LIMIT 100")
            .unwrap();
        let rows: Vec<BenchItemRow> = st
            .query_map([], |r| {
                Ok(BenchItemRow {
                    id: r.get(0)?,
                    slug: r.get(1)?,
                    name: r.get(2)?,
                    score: r.get(3)?,
                })
            })
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        let s = serde_json::to_string(&rows).unwrap();
        acc = acc.wrapping_add(s.len() as u64);
    }
    print_metric("json_100_rows", 2000, t5b.elapsed().as_nanos(), "qps");

    // 11. Metrics inc across 64 counters using fast FNV-1a HashMap (100,000 ops)
    let mnames: Vec<String> = (0..64).map(|i| format!("kboot_metric_counter_{i}")).collect();
    let mut metrics: HashMap<&str, i64, FnvBuildHasher> =
        HashMap::with_capacity_and_hasher(128, FnvBuildHasher);
    let t6 = Instant::now();
    for i in 0..100000usize {
        *metrics.entry(mnames[i & 63].as_str()).or_insert(0) += 1;
    }
    assert!(*metrics.get(mnames[0].as_str()).unwrap() > 0);
    print_metric("metrics_inc_64", 100000, t6.elapsed().as_nanos(), "ops/s");

    // 12. WakeHub publish: zero-alloc pre-allocated 512-slot ring buffer with wall-clock timestamp (50,000 ops)
    let mut ring_buf: Vec<(i64, i64, String, String, String)> = (0..512)
        .map(|_| (0, 0, String::with_capacity(64), String::with_capacity(32), String::with_capacity(128)))
        .collect();
    let t7 = Instant::now();
    for seq in 1..=50000i64 {
        let slot = ((seq - 1) & 511) as usize;
        let now_ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as i64;
        let e = &mut ring_buf[slot];
        e.0 = seq;
        e.1 = now_ms;
        e.2.clear(); e.2.push_str("ws:bench:ui-wake");
        e.3.clear(); e.3.push_str("wake");
        e.4.clear(); e.4.push_str(r#"{"topics":["messages"]}"#);
    }
    acc = acc.wrapping_add(ring_buf[0].1 as u64);
    print_metric("wakehub_publish", 50000, t7.elapsed().as_nanos(), "ops/s");

    // 13. Struct <-> JSON roundtrip via serde_json (50,000 roundtrips)
    let t8 = Instant::now();
    for _ in 0..50000 {
        let s = serde_json::to_string(&inp).unwrap();
        let d: BenchInput = serde_json::from_str(&s).unwrap();
        acc = acc.wrapping_add(d.quota as u64);
    }
    print_metric("struct_json_rt", 50000, t8.elapsed().as_nanos(), "ops/s");

    // 14. SQLite Cache Put+Get with WITHOUT ROWID (10,000 ops)
    conn.execute_batch(
        "CREATE TABLE _cache (k TEXT PRIMARY KEY, v TEXT NOT NULL, exp INTEGER NOT NULL) WITHOUT ROWID;
         CREATE TABLE _locks (name TEXT PRIMARY KEY, owner TEXT NOT NULL, epoch INTEGER NOT NULL, exp INTEGER NOT NULL) WITHOUT ROWID;
         CREATE TABLE _jobs (id TEXT PRIMARY KEY, queue TEXT NOT NULL, job_name TEXT NOT NULL, payload_json TEXT NOT NULL, status TEXT NOT NULL, attempts INTEGER NOT NULL, max_retries INTEGER NOT NULL, lease_epoch INTEGER NOT NULL, lease_expires_at_ms INTEGER NOT NULL, batch_id TEXT NOT NULL, chain_next_id TEXT NOT NULL, available_at_ms INTEGER NOT NULL, reserved_at_ms INTEGER NOT NULL, completed_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL);
         CREATE INDEX idx_jobs_claim ON _jobs(queue, status, available_at_ms);",
    )
    .unwrap();
    let t9 = Instant::now();
    for i in 0..10000i64 {
        let mut st_p = conn
            .prepare_cached("INSERT INTO _cache (k, v, exp) VALUES (?, ?, ?) ON CONFLICT(k) DO UPDATE SET v=excluded.v, exp=excluded.exp")
            .unwrap();
        st_p.execute(params!["bench:k", "bench-val-payload", 61000 + i]).unwrap();
        let mut st_g = conn
            .prepare_cached("SELECT v FROM _cache WHERE k = ? AND exp > ? LIMIT 1")
            .unwrap();
        let v: String = st_g.query_row(params!["bench:k", 1000 + i], |r| r.get(0)).unwrap();
        acc = acc.wrapping_add(v.len() as u64);
    }
    print_metric("cache_put_get", 10000, t9.elapsed().as_nanos(), "ops/s");

    // 15. Distributed Lock acquire + release cycle with WITHOUT ROWID (5,000 ops)
    let t10 = Instant::now();
    for i in 0..5000i64 {
        let existing: Option<(i64, i64)> = {
            let mut st = conn.prepare_cached("SELECT epoch, exp FROM _locks WHERE name = ?").unwrap();
            let mut rows = st.query(params!["bench:lock"]).unwrap();
            rows.next().unwrap().map(|r| (r.get(0).unwrap(), r.get(1).unwrap()))
        };
        let ep = match existing {
            None => {
                let mut ins = conn.prepare_cached("INSERT INTO _locks (name, owner, epoch, exp) VALUES (?, ?, 1, ?)").unwrap();
                ins.execute(params!["bench:lock", "tok", 6000 + i]).unwrap();
                1
            }
            Some((cur_ep, _)) => {
                let next_ep = cur_ep + 1;
                let mut upd = conn.prepare_cached("UPDATE _locks SET owner = ?, epoch = ?, exp = ? WHERE name = ? AND epoch = ? AND exp <= ?").unwrap();
                upd.execute(params!["tok", next_ep, 6000 + i, "bench:lock", cur_ep, 1000 + i]).unwrap();
                next_ep
            }
        };
        let mut rel = conn.prepare_cached("UPDATE _locks SET owner = '', exp = 0 WHERE name = ? AND owner = ? AND epoch = ?").unwrap();
        rel.execute(params!["bench:lock", "tok", ep]).unwrap();
    }
    print_metric("dist_lock_cycle", 5000, t10.elapsed().as_nanos(), "ops/s");

    // 16. Durable Job Queue lifecycle: enqueue + atomic claim + lease-fenced ack (2,000 cycles)
    let t11 = Instant::now();
    for i in 0..2000i64 {
        let jid = format!("job_{i}");
        let mut ins = conn.prepare_cached(
            "INSERT INTO _jobs (id, queue, job_name, payload_json, status, attempts, max_retries, lease_epoch, lease_expires_at_ms, batch_id, chain_next_id, available_at_ms, reserved_at_ms, completed_at_ms, created_at_ms) VALUES (?, 'default', 'send_email', '{\"to\":\"a@b.c\"}', 'pending', 0, 3, 0, 0, '', '', ?, 0, 0, ?)"
        ).unwrap();
        ins.execute(params![jid, 1000 + i, 1000 + i]).unwrap();

        conn.execute_batch("BEGIN IMMEDIATE;").unwrap();
        let (cid, ep): (String, i64) = {
            let mut sel = conn.prepare_cached(
                "SELECT id, lease_epoch FROM _jobs WHERE queue = 'default' AND status = 'pending' AND available_at_ms <= ? ORDER BY available_at_ms ASC, created_at_ms ASC LIMIT 1"
            ).unwrap();
            sel.query_row(params![2000 + i], |r| Ok((r.get(0)?, r.get(1)?))).unwrap()
        };
        let mut upd = conn.prepare_cached(
            "UPDATE _jobs SET status = 'running', attempts = attempts + 1, lease_epoch = ?, reserved_at_ms = ?, lease_expires_at_ms = ? WHERE id = ? AND status = 'pending' AND lease_epoch = ?"
        ).unwrap();
        upd.execute(params![ep + 1, 2000 + i, 32000 + i, cid, ep]).unwrap();
        conn.execute_batch("COMMIT;").unwrap();

        conn.execute_batch("BEGIN IMMEDIATE;").unwrap();
        let mut ack = conn.prepare_cached(
            "UPDATE _jobs SET status = 'completed', completed_at_ms = ?, lease_expires_at_ms = 0 WHERE id = ? AND status = 'running' AND lease_epoch = ?"
        ).unwrap();
        ack.execute(params![2000 + i, cid, ep + 1]).unwrap();
        conn.execute_batch("COMMIT;").unwrap();
        acc = acc.wrapping_add(cid.len() as u64);
    }
    print_metric("queue_enqueue_claim_ack", 2000, t11.elapsed().as_nanos(), "ops/s");
    std::hint::black_box(acc);
}
