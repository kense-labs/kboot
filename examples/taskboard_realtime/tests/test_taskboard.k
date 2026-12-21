// Integration test for Mini-Project 2: Taskboard & Realtime Collaboration
import std;
import net;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_inertia;
import kboot_realtime;

@Table("tasks")
struct kboot_models::Task {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",
    @Indexed @Column("board_slug", "TEXT", false)
    board_slug: u8[..63] = "",
    @Column("title", "TEXT", false)
    title: u8[..127] = "",
    @Column("status", "TEXT", false)
    status: u8[..31] = "todo",
}

struct CreateTaskInput {
    @Required @Slug @JsonName("boardSlug")
    board_slug: u8[..63] = "",
    @Required @MinLen(3)
    title: u8[..127] = "",
    @OneOf("todo,doing,done")
    status: u8[..31] = "todo",
    @Sensitive
    internal_note: u8[..127] = "",
}

var g_ws_hub = WsHub { .. };
var g_presence = kboot_realtime::PresenceRegistry { .. };
var g_wake_hub = kboot_realtime::WakeHub { .. };

struct BoardCtx {
    db: Db,
    events_ptr: u64 = 0,
}

@EventListener("task.created")
async fn kboot_listeners::on_task_created(ctx: const BoardCtx&, rec: kboot_ddd::DomainEventRecord, payload_json: const u8[:]) {
    let _ = rec;
    if ctx.events_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.events_ptr, 1); }
    let _ = kboot_realtime::hub_publish_ui_wake(g_wake_hub, "board", "tasks");
    let _ = kboot_realtime::ws_hub_broadcast_text(g_ws_hub, "board:live", payload_json);
}

fn main() {
    using var db = kboot_orm::db_open_using(":memory:");
    assert(db.handle != 0);
    assert(kboot::bootstrap_app(db).is_ok());

    let ev_ptr = ffi::alloc(8);
    assert(ev_ptr != 0);
    defer ffi::free(ev_ptr);
    ffi::atomic_store_i64(ev_ptr, 0);
    let ctx = BoardCtx { db: db, events_ptr: ev_ptr };

    // 1. Validation & @Sensitive redaction
    var bad = CreateTaskInput { board_slug: "Not A Slug!", title: "hi", status: "invalid", internal_note: "secret-pin" };
    var bag = ValidationBag { .. };
    assert(!kboot_validation::validate(bad, bag));
    var err422: u8[>..] = [];
    bag.format_422_json(err422);
    assert(find(err422, "board_slug") >= 0);

    var ok_in = CreateTaskInput { board_slug: "sprint-1", title: "Ship KBoot Docs", status: "doing", internal_note: "top-secret" };
    bag.clear();
    assert(kboot_validation::validate(ok_in, bag));
    var safe_json: u8[>..] = [];
    kboot_validation::format_safe_json(ok_in, safe_json);
    assert(find(safe_json, "[REDACTED]") >= 0 && find(safe_json, "top-secret") < 0);

    // 2. Live TCP WebSocket room subscriber + UoW Outbox + @EventListener broadcast
    using var l = kboot_http::tcp_socket_wrap(net::listen_tcp("127.0.0.1", 0));
    assert(kboot_http::tcp_socket_valid(l));
    using var c = kboot_http::tcp_socket_wrap(net::connect_tcp("127.0.0.1", net::local_port(l.fd), 1000));
    using var p = kboot_http::tcp_socket_wrap(net::accept(l.fd, 1000));
    assert(kboot_http::tcp_socket_valid(c) && kboot_http::tcp_socket_valid(p));
    kboot_realtime::ws_hub_subscribe(g_ws_hub, "board:live", "usr_alice", p.fd);

    let task = kboot_models::Task { id: "tsk_1", board_slug: ok_in.board_slug, title: ok_in.title, status: ok_in.status };
    var events = EventCollector { .. };
    var uow = UnitOfWork { .. };
    assert(kboot_ddd::uow_begin(uow).is_ok());
    let meta = kboot_ddd::aggregate_create("tsk");
    let corr = kboot_ddd::correlation_new("human", "alice@kense.ai", "sprint-1");
    let _ = kboot_ddd::collector_record(events, "task.created", "Task", meta, corr, safe_json[..]);
    assert(kboot_ddd::uow_stage_events(uow, events).is_ok());
    let tx_err = db.transaction() {
        let e1 = kboot_orm::insert_model(db, task);
        if e1.is_ok() {
            let _, e2 = kboot_orm::flush_uow_outbox(db, uow);
            e2
        } else {
            e1
        }
    };
    assert(tx_err.is_ok());
    assert(kboot_ddd::uow_commit(uow).is_ok());
    assert(kboot_ddd::uow_dispatch_listeners(uow, ctx) == 1 && ffi::atomic_load_i64(ev_ptr) == 1);
    assert(kboot_orm::outbox_count_status(db, "pending") == 1);

    var ws_buf: u8[>..] = [];
    var ws_msg: u8[>..] = [];
    assert(kboot_realtime::ws_recv_frame(c.fd, ws_buf, ws_msg) == kboot_realtime::WS_OP_TEXT);
    assert(find(ws_msg, "Ship KBoot Docs") >= 0 && find(ws_msg, "[REDACTED]") >= 0);

    // 3. Presence + Inertia.js v2 Partial Reload
    kboot_realtime::presence_heartbeat(g_presence, "sprint-1", "usr_alice", "{\"role\":\"lead\"}", 1000);
    var members: u8[>..] = [];
    assert(kboot_realtime::presence_list_json(g_presence, "sprint-1", members) == 1);
    var page = InertiaPage { .. };
    page.init("Boards/Show", "/boards/sprint-1", "v1.0.0")
        .prop_str("boardSlug", "sprint-1")
        .prop_int("taskCount", 1)
        .prop_raw("members", members[..]);
    using var req = kboot_http::make_request("GET", "/boards/sprint-1");
    kboot_http::req_set_header(req, "X-Inertia", "true");
    kboot_http::req_set_header(req, "X-Inertia-Version", "v1.0.0");
    kboot_http::req_set_header(req, "X-Inertia-Partial-Component", "Boards/Show");
    kboot_http::req_set_header(req, "X-Inertia-Partial-Data", "members");
    using var resp = Response { .. };
    page.render_to(req, resp);
    var rb: u8[>..] = []; let _ = kboot_http::resp_body_copy(resp, rb);
    assert(resp.status == 200 && find(rb[..], "usr_alice") >= 0 && find(rb[..], "taskCount") < 0);

    print("taskboard_realtime mini-project test passed!");
}
