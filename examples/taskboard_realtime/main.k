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

@Command("tasks.create")
struct CreateTaskCmd {
    @Required @Slug @JsonName("boardSlug")
    board_slug: u8[..63] = "",

    @Required @MinLen(3) @MaxLen(120)
    title: u8[..127] = "",

    @OneOf("todo,doing,done")
    status: u8[..31] = "todo",

    @Sensitive
    internal_note: u8[..127] = "",
}

@Query("boards.show")
struct ShowBoardQuery {
    slug: u8[..63] = "",
}

struct BoardSnapshot {
    task_count: i64 = 0,
    online_count: i64 = 0,
    members_json: u8[..1023] = "[]",
}

@Query("tasks.get")
struct GetTaskQuery {
    id: u8[..63] = "",
}

struct TaskReadResult {
    cache_hit: bool = false,
    body_json: u8[..1023] = "{}",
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
    events_ptr: u64 = 0,
}

@EventListener("task.created")
async fn kboot_listeners::on_task_created(ctx: const BoardCtx&, rec: kboot_ddd::DomainEventRecord, payload_json: const u8[:]) {
    let _ = rec;
    if ctx.events_ptr != 0 { let _ = ffi::atomic_add_i64(ctx.events_ptr, 1); }
    let _ = kboot_realtime::hub_publish_ui_wake(g_wake_hub, "board", "tasks");
    let _ = kboot_realtime::ws_hub_broadcast_text(g_ws_hub, "board:live", payload_json);
}

// Application Layer — CQRS Read Side
@QueryHandler("boards.show")
async fn kboot_queries::ask(ctx: const BoardCtx&, q: ShowBoardQuery) -> BoardSnapshot, DomainError {
    let total, err = kboot_orm::count_models<kboot_models::Task>(ctx.db);
    if !err.is_ok() { return BoardSnapshot { .. }, err; }
    var online_json: u8[>..] = [];
    let online_cnt = kboot_realtime::presence_list_json(g_presence, q.slug[..], online_json);
    return BoardSnapshot {
        task_count: total,
        online_count: online_cnt,
        members_json: kboot_ddd::clip(online_json[..], 1023),
    }, kboot_ddd::ok_err();
}

@QueryHandler("tasks.get")
async fn kboot_queries::ask(ctx: const BoardCtx&, q: GetTaskQuery) -> TaskReadResult, DomainError {
    var cached: u8[>..] = [];
    if kboot_orm::cache_get(ctx.db, q.id[..], kboot_ddd::now_ms(), cached) {
        return TaskReadResult { cache_hit: true, body_json: kboot_ddd::clip(cached[..], 1023) }, kboot_ddd::ok_err();
    }
    var row: u8[>..] = [];
    let found, err = kboot_orm::find_by_id_json<kboot_models::Task>(ctx.db, q.id[..], row);
    if !err.is_ok() { return TaskReadResult { .. }, err; }
    if !found { return TaskReadResult { .. }, kboot_ddd::err_not_found("task", q.id[..]); }
    return TaskReadResult { cache_hit: false, body_json: kboot_ddd::clip(row[..], 1023) }, kboot_ddd::ok_err();
}

// Application Layer — CQRS Write Side
@CommandHandler("tasks.create")
async fn kboot_commands::execute(ctx: const BoardCtx&, cmd: CreateTaskCmd) -> u8[>..], DomainError {
    let tid = kboot_ddd::entity_id_new("tsk");
    let task = kboot_models::Task {
        id: tid.raw,
        board_slug: cmd.board_slug,
        title: cmd.title,
        status: cmd.status,
        assignee: "unassigned",
    };

    var events = EventCollector { .. };
    var uow = UnitOfWork { .. };
    let _ = kboot_ddd::uow_begin(uow);
    let meta = kboot_ddd::aggregate_create("tsk");
    let corr = kboot_ddd::correlation_new("human", "member@kense.ai", cmd.board_slug[..]);

    var evt_pay: u8[>..] = [];
    kboot_validation::format_safe_json(cmd, evt_pay);
    let _ = kboot_ddd::collector_record(events, "task.created", "Task", meta, corr, evt_pay[..]);
    let _ = kboot_ddd::uow_stage_events(uow, events);

    {
        using var tx = kboot_orm::tx_guard_begin(ctx.db);
        if !tx.active {
            kboot_ddd::uow_rollback(uow);
            return [], kboot_ddd::err_infra("tx_begin", "failed starting transaction");
        }
        let e1 = kboot_orm::insert_model(tx.db, task);
        if !e1.is_ok() { kboot_ddd::uow_rollback(uow); return [], e1; }
        let _, e2 = kboot_orm::flush_uow_outbox(tx.db, uow);
        if !e2.is_ok() { kboot_ddd::uow_rollback(uow); return [], e2; }
        let cerr = kboot_orm::tx_guard_commit(tx);
        if !cerr.is_ok() { kboot_ddd::uow_rollback(uow); return [], cerr; }
    }
    let _ = kboot_ddd::uow_commit(uow);
    let _ = kboot_ddd::uow_dispatch_listeners(uow, ctx);

    var row_json: u8[>..] = [];
    kboot_validation::to_json(task, row_json);
    let _ = kboot_orm::cache_put(ctx.db, task.id[..], row_json[..], 30000, kboot_ddd::now_ms());
    return row_json, kboot_ddd::ok_err();
}

// Interface Layer — Thin HTTP Controllers (Zero DB/ORM access!)
@Get("/boards/{slug}")
@OpenApi("Render Inertia v2 Taskboard page", "Boards")
async fn kboot_routes::show_board(ctx: const BoardCtx&, req: Request&, resp: Response&) {
    let slug = req.param("slug");
    let snap, err = await kboot_ddd::dispatch_query<BoardSnapshot>(ctx, ShowBoardQuery { slug: kboot_ddd::clip(slug, 63) });
    if !err.is_ok() { let _ = resp.error(err); return; }

    var page = InertiaPage { .. };
    page.init("Boards/Show", req.path_str(), "v1.0.0")
        .with_title("KBoot Taskboard")
        .prop_str("boardSlug", slug)
        .prop_int("taskCount", snap.task_count)
        .prop_int("onlineCount", snap.online_count)
        .prop_raw("members", snap.members_json[..])
        .render_to(req, resp);
}

@Post("/v1/tasks")
@OpenApi("Create task and broadcast realtime wake", "Tasks")
async fn kboot_routes::create_task(ctx: const BoardCtx&, req: Request&, resp: Response&) {
    var cmd = CreateTaskCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let row_json, err = await kboot_ddd::dispatch_command<u8[>..]>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json(201, row_json[..]);
}

@Get("/v1/tasks/{id}")
@OpenApi("Fetch task (cache-aside + SQLite fallback)", "Tasks")
async fn kboot_routes::get_task(ctx: const BoardCtx&, req: Request&, resp: Response&) {
    let res, err = await kboot_ddd::dispatch_query<TaskReadResult>(ctx, GetTaskQuery { id: kboot_ddd::clip(req.param("id"), 63) });
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.header("X-Cache", if res.cache_hit { "HIT" } else { "MISS" }).json(200, res.body_json[..]);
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
