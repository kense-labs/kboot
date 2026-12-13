use axum::{
    extract::{Path, State},
    http::StatusCode,
    response::IntoResponse,
    routing::get,
    Router,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use ring::{digest, hmac, pbkdf2};
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::num::NonZeroU32;
use std::sync::{Arc, Mutex};
use std::time::Instant;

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
        [("content-type", "application/json")],
        r#"{"ok":true}"#,
    )
}

async fn db_item_handler(
    State(db): State<Arc<Mutex<Connection>>>,
    Path(id): Path<i64>,
) -> impl IntoResponse {
    let conn = db.lock().unwrap();
    let mut stmt = conn
        .prepare_cached("SELECT id, slug, name FROM items WHERE id = ? LIMIT 1")
        .unwrap();
    let res = stmt.query_row(params![id], |row| {
        Ok(ItemRow {
            id: row.get(0)?,
            slug: row.get(1)?,
            name: row.get(2)?,
        })
    });
    match res {
        Ok(item) => (
            StatusCode::OK,
            [("content-type", "application/json")],
            serde_json::to_string(&item).unwrap(),
        ),
        Err(_) => (
            StatusCode::NOT_FOUND,
            [("content-type", "application/json")],
            r#"{"error":"not_found"}"#.to_string(),
        ),
    }
}

fn run_server(port: u16, threads: usize) {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch("CREATE TABLE items (id INTEGER PRIMARY KEY, slug TEXT, name TEXT);")
        .unwrap();
    for i in 1..=20 {
        conn.execute(
            "INSERT INTO items (id, slug, name) VALUES (?, ?, ?)",
            params![i, format!("item-{i}"), format!("Item {i}")],
        )
        .unwrap();
    }
    let state = Arc::new(Mutex::new(conn));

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
            .route("/db/items/{id}", get(db_item_handler))
            .with_state(state);
        let listener = tokio::net::TcpListener::bind(format!("127.0.0.1:{port}"))
            .await
            .unwrap();
        eprintln!("rust-axum listening on http://127.0.0.1:{port} (threads={threads})");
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

    // 1. SHA-256 throughput (2000 x 4096 bytes = 8 MB) via BoringSSL/ring ARMv8 Crypto
    let payload4k: Vec<u8> = (0..4096).map(|i| ((i * 31 + 7) & 0xFF) as u8).collect();
    let mut acc: u64 = 0;
    let t0 = Instant::now();
    for _ in 0..2000 {
        let d = digest::digest(&digest::SHA256, &payload4k);
        acc = acc.wrapping_add(d.as_ref()[0] as u64);
    }
    print_metric("sha256_4kb", 2000 * 4096, t0.elapsed().as_nanos(), "B/s");

    // 2. PBKDF2-HMAC-SHA256 (5000 iterations) via ring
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

    // 3. HS256 JWT Sign + Verify (10,000 roundtrips) via ring + base64
    let secret = b"kboot-benchmark-jwt-secret-key-2026";
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    let hdr_b64 = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9";
    let claims_in = br#"{"sub":"usr_01","email":"roy@kense.ai","role":"owner","exp":4000000000}"#;
    let mut tok = String::with_capacity(256);
    let mut dec = Vec::with_capacity(128);
    let t2 = Instant::now();
    for _ in 0..10000 {
        tok.clear();
        tok.push_str(hdr_b64);
        tok.push('.');
        URL_SAFE_NO_PAD.encode_string(claims_in, &mut tok);
        let sig = hmac::sign(&key, tok.as_bytes());
        let split_at = tok.len();
        tok.push('.');
        URL_SAFE_NO_PAD.encode_string(sig.as_ref(), &mut tok);

        // Verify
        let signing_input = &tok.as_bytes()[..split_at];
        let sig_b64 = &tok.as_bytes()[split_at + 1..];
        let mut sig_bytes = [0u8; 64];
        let slen = URL_SAFE_NO_PAD.decode_slice(sig_b64, &mut sig_bytes).unwrap();
        hmac::verify(&key, signing_input, &sig_bytes[..slen]).unwrap();
        dec.clear();
        URL_SAFE_NO_PAD
            .decode_vec(&tok.as_bytes()[hdr_b64.len() + 1..split_at], &mut dec)
            .unwrap();
        acc = acc.wrapping_add(dec.len() as u64);
    }
    print_metric("jwt_sign_verify", 10000, t2.elapsed().as_nanos(), "ops/s");

    // 4. Struct validation (50,000 ops)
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

    // 5. Route matching via matchit 0.8 (Axum's radix tree, 100,000 ops)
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

    // 6. SQLite3 prepare_cached SELECT + serde_json (20,000 queries)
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

    // 7. Metrics inc across 64 counters (100,000 ops)
    let mnames: Vec<String> = (0..64).map(|i| format!("kboot_metric_counter_{i}")).collect();
    let mut metrics: HashMap<&str, i64> = HashMap::with_capacity(128);
    let t6 = Instant::now();
    for i in 0..100000usize {
        *metrics.entry(mnames[i & 63].as_str()).or_insert(0) += 1;
    }
    assert!(*metrics.get(mnames[0].as_str()).unwrap() > 0);
    print_metric("metrics_inc_64", 100000, t6.elapsed().as_nanos(), "ops/s");

    // 8. WakeHub publish (50,000 events)
    let mut ring_buf: VecDeque<(String, String, String)> = VecDeque::with_capacity(1024);
    let t7 = Instant::now();
    for _ in 0..50000 {
        if ring_buf.len() == 1024 {
            ring_buf.pop_front();
        }
        ring_buf.push_back((
            "ws:bench:ui-wake".into(),
            "wake".into(),
            r#"{"topics":["messages"]}"#.into(),
        ));
    }
    print_metric("wakehub_publish", 50000, t7.elapsed().as_nanos(), "ops/s");

    // 9. Struct <-> JSON roundtrip via serde_json (50,000 roundtrips)
    let t8 = Instant::now();
    for _ in 0..50000 {
        let s = serde_json::to_string(&inp).unwrap();
        let d: BenchInput = serde_json::from_str(&s).unwrap();
        acc = acc.wrapping_add(d.quota as u64);
    }
    print_metric("struct_json_rt", 50000, t8.elapsed().as_nanos(), "ops/s");

    // 10. SQLite Cache Put+Get (10,000 ops)
    conn.execute_batch(
        "CREATE TABLE _cache (k TEXT PRIMARY KEY, v TEXT NOT NULL, exp INTEGER NOT NULL);
         CREATE TABLE _locks (name TEXT PRIMARY KEY, owner TEXT NOT NULL, epoch INTEGER NOT NULL, exp INTEGER NOT NULL);",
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

    // 11. Distributed Lock acquire + release cycle (5,000 ops)
    let t10 = Instant::now();
    for i in 0..5000i64 {
        conn.execute_batch("BEGIN IMMEDIATE;").unwrap();
        let existing: Option<(i64, i64)> = {
            let mut st = conn.prepare_cached("SELECT epoch, exp FROM _locks WHERE name = ? LIMIT 1").unwrap();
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
        conn.execute_batch("COMMIT;").unwrap();
        let mut rel = conn.prepare_cached("UPDATE _locks SET owner = '', exp = 0 WHERE name = ? AND owner = ? AND epoch = ?").unwrap();
        rel.execute(params!["bench:lock", "tok", ep]).unwrap();
    }
    print_metric("dist_lock_cycle", 5000, t10.elapsed().as_nanos(), "ops/s");
    std::hint::black_box(acc);
}
