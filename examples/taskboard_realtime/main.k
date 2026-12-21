// Mini-Project 2: Full-Stack Taskboard & Realtime Collaboration Service
// Showcases: kboot-ddd (Aggregate, UoW, EventCollector, @EventListener),
//            kboot-validation (@Required, @MinLen, @OneOf, @Sensitive, Patch<T>),
//            kboot-orm (@Table, auto_migrate_models, flush_uow_outbox, TTL cache),
//            kboot-inertia (Inertia.js v2 SPA + partial reloads + error bags),
//            kboot-realtime (WsHub room broadcast + PresenceRegistry + WakeHub SSE).

import std;
import json;
import kboot;
import kboot.prelude;
import kboot_ddd;
import kboot_config;
import kboot_validation;
import kboot_http;
import kboot_orm;
import kboot_inertia;
import kboot_realtime;

@BoundedContext("collaboration", "1.0.0")
struct CollaborationContext {}

@Aggregate("Task", "collaboration")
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

    @Column("assignee", "TEXT", false)
    assignee: u8[..63] = "",
}

struct CreateTaskInput {
    @Required @Slug @JsonName("boardSlug")
    board_slug: u8[..63] = "",

    @Required @MinLen(3) @MaxLen(120)
    title: u8[..127] = "",

    @OneOf("todo,doing,done")
    status: u8[..31] = "todo",

    @Sensitive
    internal_note: u8[..127] = "",
}

struct TaskPatchInput {
    title: kboot_validation::Patch<u8[..127]> = Missing,
    status: kboot_validation::Patch<u8[..31]> = Missing,
}

var g_ws_hub = WsHub { .. };
var g_presence = kboot_realtime::PresenceRegistry { .. };
var g_wake_hub = kboot_realtime::WakeHub { .. };

struct BoardCtx {
    db: Db,
    events_seen: i64 = 0,
}

@EventListener("task.created")
fn kboot_listeners::on_task_created(ctx: BoardCtx&, rec: const kboot_ddd::DomainEventRecord&, payload_json: const u8[:]) {
    let _ = rec;
    ctx.events_seen += 1;
    let _ = kboot_realtime::hub_publish_ui_wake(g_wake_hub, "board", "tasks");
    let _ = kboot_realtime::ws_hub_broadcast_text(g_ws_hub, "board:live", payload_json);
}

@Get("/boards/{slug}")
@OpenApi("Render Inertia v2 Taskboard page", "Boards")
async fn kboot_routes::show_board(ctx: const BoardCtx&, req: Request&, resp: Response&) {
    await yield_now();
    let slug = req.param("slug");
    let total, err = kboot_orm::count_models<kboot_models::Task>(ctx.db);
    if !err.is_ok() { let _ = resp.error(err); return; }

    var online_json: u8[>..] = [];
    let online_cnt = kboot_realtime::presence_list_json(g_presence, slug, online_json);

    var page = InertiaPage { .. };
    page.init("Boards/Show", req.path_str(), "v1.0.0")
        .with_title("KBoot Taskboard")
        .prop_str("boardSlug", slug)
        .prop_int("taskCount", total)
        .prop_int("onlineCount", online_cnt)
        .prop_raw("members", online_json[..])
        .render_to(req, resp);
}

@Post("/v1/tasks")
@OpenApi("Create task and broadcast realtime wake", "Tasks")
async fn kboot_routes::create_task(ctx: const BoardCtx&, req: Request&, resp: Response&) {
    await yield_now();
    var input = CreateTaskInput { .. };
    if !kboot_http::bind_and_validate(req, resp, input) { return; }

    let tid = kboot_ddd::entity_id_new("tsk");
    let task = kboot_models::Task {
        id: tid.raw,
        board_slug: input.board_slug,
        title: input.title,
        status: input.status,
        assignee: "unassigned",
    };

    var events = EventCollector { .. };
    var uow = UnitOfWork { .. };
    let _ = kboot_ddd::uow_begin(uow);
    let meta = kboot_ddd::aggregate_create("tsk");
    let corr = kboot_ddd::correlation_new("human", "member@kense.ai", input.board_slug[..]);

    var evt_pay: u8[>..] = [];
    kboot_validation::format_safe_json(input, evt_pay);
    let _ = kboot_ddd::collector_record(events, "task.created", "Task", meta, corr, evt_pay[..]);
    let _ = kboot_ddd::uow_stage_events(uow, events);

    {
        using var tx = kboot_orm::tx_guard_begin(ctx.db);
        if !tx.active {
            kboot_ddd::uow_rollback(uow);
            let _ = resp.error(kboot_ddd::err_infra("tx_begin", "failed starting transaction"));
            return;
        }
        let e1 = kboot_orm::insert_model(tx.db, task);
        if !e1.is_ok() {
            kboot_ddd::uow_rollback(uow);
            let _ = resp.error(e1);
            return;
        }
        let _, e2 = kboot_orm::flush_uow_outbox(tx.db, uow);
        if !e2.is_ok() {
            kboot_ddd::uow_rollback(uow);
            let _ = resp.error(e2);
            return;
        }
        let cerr = kboot_orm::tx_guard_commit(tx);
        if !cerr.is_ok() {
            kboot_ddd::uow_rollback(uow);
            let _ = resp.error(cerr);
            return;
        }
    }
    let _ = kboot_ddd::uow_commit(uow);
    var mctx = BoardCtx { db: ctx.db, events_seen: ctx.events_seen };
    let _ = kboot_ddd::uow_dispatch_listeners(uow, mctx);

    // Warm durable TTL cache for fast reads
    var row_json: u8[>..] = [];
    kboot_validation::to_json(task, row_json);
    let _ = kboot_orm::cache_put(ctx.db, task.id[..], row_json[..], 30000, kboot_ddd::now_ms());
    let _ = resp.json(201, row_json[..]);
}

@Get("/v1/tasks/{id}")
@OpenApi("Fetch task (cache-aside + SQLite fallback)", "Tasks")
async fn kboot_routes::get_task(ctx: const BoardCtx&, req: Request&, resp: Response&) {
    await yield_now();
    let id = req.param("id");
    var cached: u8[>..] = [];
    if kboot_orm::cache_get(ctx.db, id, kboot_ddd::now_ms(), cached) {
        let _ = resp.header("X-Cache", "HIT").json(200, cached[..]);
        return;
    }
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Task>(ctx.db, id, row);
    if !err.is_ok() { let _ = resp.error(err); return; }
    if !found { let _ = resp.error(kboot_ddd::err_not_found("task", id)); return; }
    let _ = resp.header("X-Cache", "MISS").json(200, row[..]);
}

fn apply_task_patch(task: kboot_models::Task&, patch: const TaskPatchInput&) {
    match patch.title {
        Present p => { task.title = p.value; },
        Null => { task.title = ""; },
        Missing => {},
    }
    match patch.status {
        Present p => { task.status = p.value; },
        Null => {},
        Missing => {},
    }
}

fn main() {
    var app = kboot::configure("TaskboardRealtime", "0.7.0");
    let _ = app.with_db("taskboard.db").with_port(8010);

    using var db = kboot_orm::db_open_using(app.db_path[..]);
    if db.handle == 0 {
        write_stderr("taskboard: failed opening SQLite database\n");
        exit(1);
    }
    if !kboot::bootstrap_app(db).is_ok() {
        write_stderr("taskboard: failed bootstrapping tables\n");
        exit(1);
    }

    let ctx = BoardCtx { db: db, .. };
    exit(kboot::serve_app(app, db, ctx).join());
}
