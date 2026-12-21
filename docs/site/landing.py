"""Full-stack framework landing page generator for KBoot (KUI monochrome craft + klang-aligned scroll-morphing code spotlight)."""
import html
import re


def _t(zh, zh_text, en_text):
    return zh_text if zh else en_text


# ---------------------------------------------------------------------------
# Build-time syntax highlighter producing KUI token spans
# (kw, at, dt, fu, st, dv, co, op, cn) — matches style.css --doc-* palette
# ---------------------------------------------------------------------------
_K_KEYWORDS = {
    "import", "namespace", "struct", "enum", "type", "fn", "export", "let",
    "var", "const", "if", "else", "while", "for", "in", "loop", "match",
    "return", "break", "continue", "as", "from", "defer", "errdefer", "using",
    "async", "await", "root", "inline", "checkfree", "decorator", "test", "pub",
}
_K_TYPES = {
    "bool", "varint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64",
    "f32", "f64", "void",
}
_K_CONSTS = {"true", "false", "null", "self"}

_K_TOKEN_RE = re.compile(
    r"(?P<co>//[^\n]*|/\*[\s\S]*?\*/)"
    r"|(?P<st>\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*')"
    r"|(?P<at>@[A-Za-z_][A-Za-z0-9_]*)"
    r"|(?P<dv>\b0[xX][0-9a-fA-F]+\b|\b[0-9]+(?:\.[0-9]+)?\b)"
    r"|(?P<id>\b[A-Za-z_][A-Za-z0-9_]*\b)"
    r"|(?P<op>::|->|=>|\.\.|[+\-*/%=&|^!<>~?:;,.])"
)

_KCL_KEYWORDS = {
    "package", "dependencies", "service", "route", "env", "proxy", "dev",
    "workspace", "target", "build", "server", "database", "cluster",
}
_KCL_TOKEN_RE = re.compile(
    r"(?P<co>#[^\n]*|//[^\n]*)"
    r"|(?P<st>\"(?:\\.|[^\"\\])*\")"
    r"|(?P<dv>\b[0-9]+(?:\.[0-9]+)?\b)"
    r"|(?P<at>\b[A-Za-z_][A-Za-z0-9_.-]*(?=\s*=))"
    r"|(?P<id>\b[A-Za-z_][A-Za-z0-9_]*\b)"
    r"|(?P<op>[=:,])"
)


def _highlight_line(line, lang="k"):
    if lang == "kcl":
        out = []
        pos = 0
        for m in _KCL_TOKEN_RE.finditer(line):
            if m.start() > pos:
                out.append(html.escape(line[pos:m.start()]))
            kind = m.lastgroup
            tok = m.group(0)
            esc = html.escape(tok)
            if kind == "id":
                if tok in _KCL_KEYWORDS:
                    out.append(f'<span class="kw">{esc}</span>')
                elif tok in ("true", "false", "null"):
                    out.append(f'<span class="cn">{esc}</span>')
                else:
                    out.append(esc)
            else:
                out.append(f'<span class="{kind}">{esc}</span>')
            pos = m.end()
        if pos < len(line):
            out.append(html.escape(line[pos:]))
        return "".join(out)

    out = []
    pos = 0
    n = len(line)
    for m in _K_TOKEN_RE.finditer(line):
        if m.start() > pos:
            out.append(html.escape(line[pos:m.start()]))
        kind = m.lastgroup
        tok = m.group(0)
        esc = html.escape(tok)
        if kind == "id":
            if tok in _K_KEYWORDS:
                out.append(f'<span class="kw">{esc}</span>')
            elif tok in _K_TYPES:
                out.append(f'<span class="dt">{esc}</span>')
            elif tok in _K_CONSTS:
                out.append(f'<span class="cn">{esc}</span>')
            else:
                j = m.end()
                while j < n and line[j] == " ":
                    j += 1
                if j < n and line[j] == "(":
                    out.append(f'<span class="fu">{esc}</span>')
                elif tok[0].isupper():
                    out.append(f'<span class="dt">{esc}</span>')
                else:
                    out.append(esc)
        else:
            out.append(f'<span class="{kind}">{esc}</span>')
        pos = m.end()
    if pos < n:
        out.append(html.escape(line[pos:]))
    return "".join(out)


def _render_code_rows(code, lang="k", focus_lines=None, added_lines=None, callouts=None):
    """Render clean, uninterrupted syntax-highlighted code rows with Spotlight focus, + diff rails, and subtle numbered margin-comment anchor pins."""
    lines = code.strip("\n").split("\n")
    focus_set = set(focus_lines or [])
    added_set = set(added_lines or [])
    callout_map = callouts or {}
    ann_index = {ln_no: i + 1 for i, ln_no in enumerate(sorted(callout_map.keys()))}
    has_focus = len(focus_set) > 0
    has_added = len(added_set) > 0
    rows = []
    for idx, ln in enumerate(lines, 1):
        hl = _highlight_line(ln, lang) if ln else " "
        cls_parts = ["kb-cl"]
        if has_focus:
            cls_parts.append("is-focus" if idx in focus_set else "is-dim")
        if idx in added_set:
            cls_parts.append("is-added")
        ann_attr = ""
        pin_html = ""
        if idx in ann_index:
            ann_no = ann_index[idx]
            c_tag = callout_map[idx][0]
            cls_parts.append("has-ann")
            ann_attr = f' data-ann-id="{ann_no}"'
            pin_html = (
                f'<button type="button" class="kb-ann-pin" data-ann-ref="{ann_no}" '
                f'aria-label="{html.escape(c_tag)}">{ann_no}</button>'
            )
        if has_added:
            gutter = (
                '<em class="kb-diff-mark" aria-hidden="true">+</em>'
                if idx in added_set
                else '<em class="kb-diff-mark is-empty" aria-hidden="true"></em>'
            )
        else:
            gutter = ""
        rows.append(
            f'<span class="{" ".join(cls_parts)}" data-ln="{idx}"{ann_attr}>'
            f'<i>{idx}</i>{gutter}<code>{hl}</code>{pin_html}</span>'
        )
    return "\n".join(rows)


def _render_margin_notes(callouts, zh=False):
    """Render KUI-native right-margin annotation cards anchored to specific code lines."""
    if not callouts:
        return ""
    ordered = sorted(callouts.items(), key=lambda kv: kv[0])
    cards = []
    for ann_no, (ln_no, (c_tag, c_text)) in enumerate(ordered, 1):
        esc_tag = html.escape(c_tag)
        cards.append(
            f'<article class="kb-margin-card" data-ann-id="{ann_no}" data-for-line="{ln_no}" tabindex="0">'
            f'<div class="kb-margin-card-top">'
            f'<span class="kb-margin-num" aria-hidden="true">{ann_no}</span>'
            f'<code class="kb-margin-tag" title="{esc_tag}">{esc_tag}</code>'
            f'<span class="kb-margin-ln">L{ln_no}</span>'
            f'</div>'
            f'<p class="kb-margin-msg">{html.escape(c_text)}</p>'
            f'</article>'
        )
    head_lbl = _t(zh, "批注", "Notes")
    return (
        f'<aside class="kb-margin-notes" aria-label="{head_lbl}">'
        f'<div class="kb-margin-head">'
        f'<span class="kb-margin-head-label">{head_lbl}</span>'
        f'<span class="kb-margin-count">{len(ordered):02d}</span>'
        f'</div>'
        f'<div class="kb-margin-list" data-margin-list>{"".join(cards)}</div>'
        f'</aside>'
    )


def _format_focus_range(focus_lines):
    if not focus_lines:
        return ""
    lo, hi = min(focus_lines), max(focus_lines)
    return f"L{lo}" if lo == hi else f"L{lo}–L{hi}"


def render_scrolly_walkthrough(root, zh, embedded=False):
    """Render the klang-aligned Code Hike Spotlight & FLIP scroll-morphing code tutorial."""
    pkg_base = f"{root}docs/zh/packages/" if zh else f"{root}docs/packages/"
    tut_base = f"{root}docs/zh/tutorial/" if zh else f"{root}docs/tutorial/"
    arch_href = f"{root}docs/zh/architecture.html" if zh else f"{root}docs/architecture.html"

    # Progressive 6-step code evolution: shared lines intentionally persist across adjacent steps
    # so the FLIP Magic-Move engine glides them cleanly while new `+` lines morph in!
    scrolly_steps = [
        (
            "model",
            "01",
            _t(zh, "声明 DDD 聚合与 @Table 数据模型", "Declare DDD Aggregate & @Table Model"),
            _t(zh, "一行 import kboot.prelude; 解锁裸装饰器。在 kboot_models 命名空间标注 @Aggregate 与 @Table，启动时自动建表建索引，零反射扫描。", "One import kboot.prelude; unlocks bare decorators. Annotate @Aggregate and @Table in kboot_models for compile-time DDL & indexes with zero reflection."),
            [
                _t(zh, "字段定长栈内存 u8[..63]，零堆碎片与零 GC 停顿", "Fixed-cap stack strings u8[..63] — zero heap churn or GC"),
                _t(zh, "version + updated_at_ms 原生支持 CAS 乐观并发锁", "version + updated_at_ms built-in for CAS optimistic locking"),
            ],
            "examples/orders_api/main.k",
            "kboot-ddd · kboot-orm",
            "k",
            f"{pkg_base}kboot-orm.html",
            f"{tut_base}ch01-mental-model.html",
            _t(zh, "第 1 步 · 编译期展开 CREATE TABLE + 索引 DDL", "Step 1 · Compile-time CREATE TABLE & index DDL"),
            _t(zh, "编译期输出 -> CREATE TABLE orders + idx_orders_customer_email（0 反射）", "Compile-time output -> CREATE TABLE orders + index DDL (0 reflection)"),
            [3, 4, 5, 6, 7, 12, 13],
            [3, 4, 6, 8, 12],
            {
                4: (_t(zh, "@Table(\"orders\")", "@Table(\"orders\")"), _t(zh, "放入 kboot_models 命名空间，bootstrap_app(db) 自动执行建表与索引", "Placed in kboot_models; bootstrap_app(db) auto-creates tables & indexes")),
                13: (_t(zh, "version: i64", "version: i64"), _t(zh, "配合 AggregateMeta 与 db_cas_version 保证高并发零丢更新", "Pairs with AggregateMeta & db_cas_version for zero lost updates")),
            },
            """import kboot.prelude;

@Aggregate("Order", "billing")
@Table("orders")
struct kboot_models::Order {
    @PrimaryKey @Column("id", "TEXT", false)
    id: u8[..63] = "",
    @Indexed @Column("email", "TEXT", false)
    email: u8[..127] = "",
    @Column("amount_cents", "INTEGER", false)
    amount_cents: i64 = 0,
    @Column("version", "INTEGER", false)
    version: i64 = 1,
    @Column("updated_at_ms", "INTEGER", false)
    updated_at_ms: i64 = 0,
}""",
        ),
        (
            "route",
            "02",
            _t(zh, "声明薄异步控制器、角色守卫、128B LUT 校验与 CQRS 命令派发", "Add Thin Async-First Controller, Role Guard & CQRS Dispatch"),
            _t(zh, "默认即异步（@Get / @Post / @AuthGuard 均面向 async fn，同步逃生口统一使用 @GetSync / @PostSync）。接口层严禁直连数据库——控制器只做校验并通过编译期总线 dispatch_command 派发命令。", "Async-First by default (@Get / @Post / @AuthGuard target async fn; explicit sync escape hatches use @GetSync / @PostSync). Controllers never touch ctx.db — they validate input and dispatch typed @Command structs via dispatch_command."),
            [
                _t(zh, "128 字节查找表校验，一次性收集全部字段返回 422 JSON", "128B LUT validation collects every field error into 422 JSON"),
                _t(zh, "接口层零 DB 耦合：编译期静态重载派发到 @CommandHandler", "Zero DB in controllers: compile-time overload dispatch to @CommandHandler"),
            ],
            "examples/orders_api/main.k",
            "kboot-http · CQRS Interface",
            "k",
            f"{pkg_base}kboot-http.html",
            f"{tut_base}ch02-http-validation.html",
            _t(zh, "第 2 步 · 异步薄控制器、@Throttle 限流与编译期 CQRS 派发", "Step 2 · Thin async controller, @Throttle & compile-time CQRS dispatch"),
            _t(zh, "task_scope -> @AuthGuard -> @Throttle -> 422 -> dispatch_command（0 反射）", "task_scope -> @AuthGuard -> @Throttle -> 422 -> dispatch_command (0 reflection)"),
            [3, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20],
            [3, 9, 10, 11, 12, 13, 17, 18],
            {
                11: (_t(zh, "@Throttle(60, 60000)", "@Throttle(60, 60000)"), _t(zh, "编译期绑定无锁原子滑动窗口限流器，超限自动返回 429 + Retry-After", "Compile-time lock-free sliding-window limiter returning 429 + Retry-After")),
                13: (_t(zh, "async fn 默认路由", "Async-First Route"), _t(zh, "@Post 默认绑定 async fn（同步逃生口用 @PostSync）；需要 I/O 时直接 await，无需样板 yield", "@Post targets async fn by default (use @PostSync for sync); await I/O directly with zero boilerplate")),
                18: (_t(zh, "dispatch_command<OrderView>", "dispatch_command<OrderView>"), _t(zh, "编译期零反射 CQRS 写总线：控制器严禁直连 DB，只校验并派发给 @CommandHandler", "Compile-time zero-reflection CQRS write bus: controllers never touch DB, delegating cleanly to @CommandHandler")),
            },
            """import kboot.prelude;

@Command("orders.create")
struct CreateOrderCmd {
    @Required @Email @JsonName("customerEmail") email: u8[..127] = "",
    @Range(1, 100000000) @JsonName("amountCents") amount_cents: i64 = 0,
}

@Post("/v1/orders")
@RequireRole("operator")
@Throttle(60, 60000)
@OpenApi("Create order", "Orders")
async fn kboot_routes::create_order(
    ctx: const AppCtx&, req: Request&, resp: Response&
) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) { return; }
    let view, err = await kboot_ddd::dispatch_command<OrderView>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, view);
}""",
        ),
        (
            "tx_outbox",
            "03",
            _t(zh, "在应用层 @CommandHandler 独占 using var 事务、CAS 与外箱", "Own using var RAII Transaction, CAS & Outbox in @CommandHandler"),
            _t(zh, "事务与持久化边界严格归属应用层 @CommandHandler（namespace kboot_commands）：用 using var tx 自动管理回滚，同事务完成 CAS 更新与 Outbox 外箱落库，提交后派发异步 @EventListener。", "Transactions and persistence belong exclusively to the Application Layer @CommandHandler (namespace kboot_commands): using var tx guards rollback on early return or cancel, sharing one ACID commit across CAS and Outbox before firing @EventListener."),
            [
                _t(zh, "using var tx 在早退或 async 取消时自动 ROLLBACK，零连接/事务泄漏", "using var tx auto-rolls back on early return or async cancel"),
                _t(zh, "经 OptimisticLock.tla、OutboxRelay.tla 与 AsyncTaskCancelDispose.tla 证明", "Verified by OptimisticLock.tla, OutboxRelay.tla & AsyncTaskCancelDispose.tla"),
            ],
            "examples/orders_api/main.k",
            "kboot-ddd · kboot-orm · CQRS Write",
            "k",
            f"{pkg_base}kboot-orm-transactions.html",
            f"{tut_base}ch04-orm-transactions.html",
            _t(zh, "第 3 步 · 应用层 @CommandHandler 独占 using var tx + CAS + Outbox", "Step 3 · Application @CommandHandler owns using var tx + CAS + Outbox"),
            _t(zh, "TLC 2.19 验证 -> NoLostUpdate · NoPhantomOutbox · CancelSafeDispose", "TLC 2.19 verified -> NoLostUpdate · NoPhantomOutbox · CancelSafeDispose"),
            [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19],
            [3, 4, 10, 11, 12, 15, 18],
            {
                3: (_t(zh, "@CommandHandler", "@CommandHandler"), _t(zh, "应用层写模型处理器独占事务与持久化，与 HTTP 路由完全解耦并可独立单测", "Application write handler owns transactions & persistence, decoupled from HTTP for direct unit testing")),
                10: (_t(zh, "using var tx", "using var tx"), _t(zh, "作用域退出或 async 取消自动触发 dispose() 回滚未提交事务", "Automatically rolls back uncommitted transactions via dispose() on exit or cancel")),
                12: (_t(zh, "flush_uow_outbox", "flush_uow_outbox"), _t(zh, "与 db_cas_version 共享同一事务，回滚时自动撤销全部事件", "Shares the ACID transaction with CAS; rollback drops every staged event")),
            },
            """import kboot.prelude;

@CommandHandler("orders.create")
async fn kboot_commands::execute(
    ctx: const AppCtx&, cmd: CreateOrderCmd
) -> OrderView, DomainError {
    var events = EventCollector { .. };
    var uow = UnitOfWork { .. };
    let _ = uow.begin().and_then() { uow.stage_events(events) };
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    let tx_err = kboot_orm::db_cas_version(tx.db, "orders", meta).and_then() {
        let _, e2 = kboot_orm::flush_uow_outbox(tx.db, uow); e2
    };
    if !tx_err.is_ok() { let _ = uow.rollback(); return OrderView { .. }, tx_err; }
    let cerr = kboot_orm::tx_guard_commit(tx);
    if !cerr.is_ok() { let _ = uow.rollback(); return OrderView { .. }, cerr; }
    let _ = uow.commit();
    let _ = kboot_ddd::uow_dispatch_listeners(uow, ctx);
    return to_order_view(cmd), kboot_ddd::ok_err();
}""",
        ),
        (
            "workflow",
            "04",
            _t(zh, "升级异步持久化工作流、非阻塞信号等待与 Saga 补偿", "Add Async Memoized Workflow, Non-Blocking Signals & Saga Compensation"),
            _t(zh, "跨小时/跨天长流程直接标注异步 @WorkflowDef（同步版本用 @WorkflowDefSync）：记忆化 wf_step 防二次扣款，await wf_wait_signal_async 非阻塞等待审批，拒绝时幂等逆序补偿。", "Annotate long-running flows with async @WorkflowDef (or @WorkflowDefSync): memoized wf_step prevents double charges, await wf_wait_signal_async parks non-blockingly, and rejections compensate idempotently."),
            [
                _t(zh, "零外部 Temporal 集群，WorkflowRunGuard 在 async 取消时自动安全收口", "Embedded durable state machine with cancel-safe WorkflowRunGuard"),
                _t(zh, "经 WorkflowSignal.tla、JobQueueLease.tla 与 AsyncJobLeaseCancel.tla 验证", "Formally verified by WorkflowSignal.tla & AsyncJobLeaseCancel.tla"),
            ],
            "examples/payout_saga/main.k",
            "kboot-queue · kboot-workflow",
            "k",
            f"{pkg_base}kboot-workflow-signals-saga.html",
            f"{tut_base}ch08-workflows-saga.html",
            _t(zh, "第 4 步 · 异步 @WorkflowDef + 非阻塞 await 信号 + 逆序补偿", "Step 4 · Async @WorkflowDef + non-blocking await signal + Saga"),
            _t(zh, "TLC 2.19 验证 -> NoLostWakeup · SignalConsumedAtMostOnce · 逆序补偿", "TLC 2.19 verified -> NoLostWakeup · SignalConsumedAtMostOnce · Idempotent Saga"),
            [4, 5, 6, 7, 8, 9, 12, 13, 14, 16, 17, 18],
            [4, 8, 12, 13, 17, 18],
            {
                8: (_t(zh, "wf_step", "wf_step"), _t(zh, "崩溃重启重放直接命中已落库结果，永不二次扣款", "Replays persisted output on crash recovery — never executes side effects twice")),
                13: (_t(zh, "await wf_wait_signal_async", "await wf_wait_signal_async"), _t(zh, "非阻塞协程挂起等待审批信号，同时兼容查收件箱与停泊原子事务", "Non-blocking coroutine wait for approval signals with zero lost wakeups")),
            },
            """import kboot.prelude;

@WorkflowDef("payout.disburse", 1)
async fn kboot_workflows::disburse_payout(
    db: Db, ctx: const PayoutCtx&, wf_id: const u8[:]
) -> bool {
    var held: u8[>..] = [];
    let ok = kboot_workflow::wf_step(db, wf_id, "hold", held) { out =>
        reserve_merchant_balance(ctx, out)
    };
    if !ok { let _ = kboot_workflow::wf_fail(db, wf_id, "hold_failed"); return false; }
    var sig: u8[>..] = [];
    if !(await kboot_workflow::wf_wait_signal_async(db, wf_id, "kyc.ok", 25, 5000, sig)) {
        return false;
    }
    if find(sig, "rejected") >= 0 {
        let _ = kboot_workflow::wf_mark_compensated(db, wf_id, "hold");
        let _ = kboot_workflow::wf_fail(db, wf_id, "kyc_rejected");
        return false;
    }
    return kboot_workflow::wf_complete(db, wf_id, "{\\"ok\\":true}").is_ok();
}""",
        ),
        (
            "realtime",
            "05",
            _t(zh, "接通异步 WebSocket 房间广播与 Inertia v2 局部重载", "Wire Async WebSocket Rooms, Presence & Inertia v2 Partial Reload"),
            _t(zh, "同一异步进程无缝托管 RFC 6455 WebSocket 房间（using var + conn_gen 代际围栏）、PresenceRegistry 在线状态与 Inertia.js v2 首屏水合 / 局部重载。", "Serve RFC 6455 WebSocket rooms (using var + conn_gen fencing), PresenceRegistry, and Inertia.js v2 partial prop reloads from one native async binary."),
            [
                _t(zh, "ws_upgrade_request_with_origin 严防跨站 WebSocket 劫持", "Origin allowlist blocks Cross-Site WebSocket Hijacking (CSWSH)"),
                _t(zh, "经 WsHubLifecycle.tla 验证并发断连零误杀新连接", "Verified by WsHubLifecycle.tla for fd-reuse safety"),
            ],
            "examples/taskboard_realtime/main.k",
            "kboot-realtime · kboot-inertia",
            "k",
            f"{pkg_base}kboot-realtime-hub.html",
            f"{tut_base}ch06-realtime-inertia.html",
            _t(zh, "第 5 步 · RFC 6455 房间推送 + 异步 Inertia v2 局部刷新", "Step 5 · RFC 6455 room broadcast + async Inertia v2 partial JSON"),
            _t(zh, "TLC 2.19 验证 -> WsHubLifecycle · 防 CSWSH · Inertia Partial-Data", "TLC 2.19 verified -> WsHubLifecycle · CSWSH guard · Inertia Partial-Data"),
            [5, 6, 7, 8, 13, 14, 15, 16, 18, 19, 20, 21],
            [5, 6, 7, 15, 16, 19, 20, 21],
            {
                6: (_t(zh, "subscribe_gen", "subscribe_gen"), _t(zh, "颁发单调 conn_gen 代际围栏，防止 OS 复用 fd 误杀新连接", "Issues monotonic conn_gen fence preventing stale fd teardown")),
                16: (_t(zh, "dispatch_query<BoardSnapshot>", "dispatch_query<BoardSnapshot>"), _t(zh, "通过 CQRS 读总线拉取看板投影快照，控制器零 SQL 耦合", "Fetches board projection via CQRS read bus — zero SQL in controller")),
                21: (_t(zh, "page.render_to", "page.render_to"), _t(zh, "直接渲染至异步 Response：首屏输出水合 HTML，站内跳转仅返回增量 props JSON", "Renders directly into async Response: hydrated HTML on first hit, filtered JSON on SPA nav")),
            },
            """import kboot.prelude;

fn on_ws_connect(hub: WsHub&, reg: PresenceRegistry&,
                 sock: i64, req: const Request&, resp: Response&) {
    if kboot_realtime::ws_upgrade_request_with_origin(req, resp, "https://app.k.dev") {
        let gen = hub.subscribe_gen("board:42", "u_1", sock);
        let _ = reg.heartbeat("board:42", "u_1", "{}", kboot_ddd::now_ms());
        let _ = kboot_realtime::ws_hub_broadcast_text(hub, "board:42", "{\\"ev\\":\\"moved\\"}");
        defer { let _ = hub.close_client_fenced(sock, gen); }
    }
}

@Get("/boards/{slug}")
async fn kboot_routes::show_board(ctx: const AppCtx&, req: Request&, resp: Response&) {
    let q = ShowBoardQuery { slug: kboot_ddd::clip(req.param("slug"), 63) };
    let snap, err = await kboot_ddd::dispatch_query<BoardSnapshot>(ctx, q);
    if !err.is_ok() { let _ = resp.error(err); return; }
    var page = InertiaPage { .. };
    let _ = page.init("Boards/Show", req.path_str(), "v2.4")
        .prop_raw("members", snap.members_json[..]);
    page.render_to(req, resp);
}""",
        ),
        (
            "mesh",
            "06",
            _t(zh, "一键编排 5 进程微服务网格与热重载集群", "Orchestrate a 5-Process Service Mesh & Hot-Reload Cluster"),
            _t(zh, "用 kboot.dev.kcl 声明多副本账本与网关集群，kboot dev 自动增量编译 + 平滑滚动重启，配合三态熔断器与租约围栏 Idempotency-Key 通过 6 场真实竞态风暴。", "Declare multi-replica clusters in kboot.dev.kcl with scoped hot reload, backed by CircuitBreaker and fenced Idempotency-Key verified live on 5 OS processes."),
            [
                _t(zh, "内置纯 K Round-Robin 代理，编译出错保留旧健康进程", "Built-in Pure-K Round-Robin proxy; atomic binary swap on save"),
                _t(zh, "经 CircuitBreaker.tla 与 IdempotencyInbox.tla 形式化证明", "Formally verified by CircuitBreaker.tla & IdempotencyInbox.tla"),
            ],
            "tests/kpm_cluster/kboot.dev.kcl",
            "kboot-mesh · kboot-cli",
            "kcl",
            f"{pkg_base}kboot-cli-dev.html",
            f"{tut_base}ch09-mesh-cluster.html",
            _t(zh, "第 6 步 · kboot.dev.kcl 声明 3×ledger + 2×gateway 集群", "Step 6 · kboot.dev.kcl declarative 3×ledger + 2×gateway cluster"),
            _t(zh, "实测通过 -> 5 进程真实集群 · 杀进程自动故障转移 · 6 场竞态风暴 PASS", "Verified live -> 5 OS processes · kill failover · 6 race storms PASS"),
            [2, 3, 4, 5, 10, 11, 12, 13, 14, 15, 16, 17, 18],
            [5, 13, 17],
            {
                5: (_t(zh, "workers = 3", "workers = 3"), _t(zh, "自动分配 19100/19101/19102 三个 OS 进程并注册健康心跳", "Spawns 19100/19101/19102 OS processes with live health heartbeats")),
                17: (_t(zh, "UPSTREAM = \"ledger\"", "UPSTREAM = \"ledger\""), _t(zh, "网关自动集成 Round-Robin、三态熔断器与租约幂等键", "Gateway wires Round-Robin, CircuitBreaker & fenced Idempotency-Key")),
            },
            """# kboot.dev.kcl — 声明式本地 5 进程微服务开发集群
service "ledger" {
    entry = "ledger_svc.k"
    port = 19100
    workers = 3
    prefix = "/ledger"
    env = { DB_PATH = "/tmp/kpm_mesh.db" }
}

service "gateway" {
    entry = "gateway_svc.k"
    port = 19200
    workers = 2
    prefix = "/v1"
    env = {
        DB_PATH = "/tmp/kpm_mesh.db",
        UPSTREAM = "ledger",
        IDEM_TTL_MS = "15000"
    }
}""",
        ),
    ]

    scrolly_steps_html = []
    scrolly_frames_html = []
    scrolly_dots_html = []

    for idx, (
        sid, num, title, desc, bullets, fname, pkg_badge, lang,
        doc_link, ch_link, caption, status_line, focus_lines, added_lines, callouts, code
    ) in enumerate(scrolly_steps):
        active_cls = " is-active" if idx == 0 else ""
        bullets_html = "".join(f'<li>{html.escape(b)}</li>' for b in bullets)
        focus_lbl = _format_focus_range(focus_lines)
        scrolly_steps_html.append(
            f'<article class="kb-scrolly-step{active_cls}" data-scrolly-step="{idx}" data-scrolly-id="{sid}" tabindex="0">'
            f'<div class="kb-scrolly-step-meta">'
            f'<span class="kb-scrolly-num">{num}</span>'
            f'<span class="kb-chip-tag">{html.escape(pkg_badge)}</span>'
            f'</div>'
            f'<h3>{html.escape(title)}</h3>'
            f'<p>{html.escape(desc)}</p>'
            f'<ul class="kb-check-list">{bullets_html}</ul>'
            f'<div class="kb-tour-links">'
            f'<a class="kb-inline-link" href="{doc_link}">{_t(zh, "模块手册", "Module docs")} <span aria-hidden="true">→</span></a>'
            f'<a class="kb-inline-link kb-inline-link--muted" href="{ch_link}">{_t(zh, "精读对应章节", "Read chapter")}</a>'
            f'</div></article>'
        )

        rows_html = _render_code_rows(
            code, lang=lang, focus_lines=focus_lines, added_lines=added_lines, callouts=callouts
        )
        notes_html = _render_margin_notes(callouts, zh=zh)
        scrolly_frames_html.append(
            f'<div class="kb-scrolly-frame{active_cls}" data-scrolly-frame="{idx}" '
            f'data-filename="{html.escape(fname)}" data-badge="{html.escape(pkg_badge)}" '
            f'data-caption="{html.escape(caption)}" data-focus-range="{html.escape(focus_lbl)}" '
            f'data-status="{html.escape(status_line)}" data-raw="{html.escape(code.strip())}"'
            f'{"" if idx == 0 else " hidden"}>'
            f'<div class="kb-scrolly-stage-split">'
            f'<div class="kb-scrolly-code-col">'
            f'<pre class="kb-code-pre kb-scrolly-pre"><code class="kb-code-lines" data-lang="{lang}">{rows_html}</code></pre>'
            f'</div>'
            f'<svg class="kb-ann-svg" aria-hidden="true"></svg>'
            f'{notes_html}'
            f'</div>'
            f'</div>'
        )

        scrolly_dots_html.append(
            f'<button type="button" class="kb-scrolly-dot{active_cls}" data-scrolly-jump="{idx}" '
            f'aria-label="{num} {html.escape(title)}" title="{num} {html.escape(title)}">{num}</button>'
        )

    first = scrolly_steps[0]
    first_focus = _format_focus_range(first[12])
    sec_cls = "kb-scrolly kb-scrolly--embedded" if embedded else "k-section k-bounds kb-scrolly"
    head_link = "" if embedded else f'<a class="k-more-link" href="{arch_href}">{_t(zh, "深入框架架构", "Read architecture")} <span aria-hidden="true">→</span></a>'
    return f"""<section class="{sec_cls}" data-kb-scrolly aria-label="{_t(zh, "滚动变幻代码教程", "Scroll-morphing code walkthrough")}">
    <div class="k-section-head">
      <div>
        <h2>{_t(zh, "向下滚动，代码随全栈架构逐行流畅变幻", "Scroll through the stack — code morphs line-by-line")}</h2>
        <p class="k-section-note">{_t(zh, "对齐 klang 教程的 Spotlight 聚光灯与 FLIP 逐行变形动效：滚动或点击左侧步骤卡片，公共代码行平滑滑移至新位置，新增 + 行柔亮展开；右侧文档批注栏以引导线精准锚定关键代码行，保持代码区纯净连续。", "Aligned with klang's Spotlight & FLIP line-morphing choreography: scroll or click any step on the left to glide shared lines into place and animate + additions, while right-side margin comments anchor cleanly to key lines with leader connectors so the code stays uninterrupted.")}</p>
      </div>
      {head_link}
    </div>

    <div class="kb-scrolly-layout">
      <div class="kb-scrolly-steps">
        {"".join(scrolly_steps_html)}
      </div>

      <div class="kb-scrolly-stage-col">
        <div class="kb-scrolly-sticky">
          <div class="kb-code-window kb-scrolly-window">
            <div class="kb-code-head">
              <div class="kb-code-file">
                <span class="kb-code-dots" aria-hidden="true"><i></i><i></i><i></i></span>
                <span data-scrolly-filename>{html.escape(first[5])}</span>
              </div>
              <div class="kb-code-actions">
                <span class="kb-code-badge" data-scrolly-badge>{html.escape(first[6])}</span>
                <button type="button" class="kb-code-copy" data-scrolly-copy data-kb-copy="{html.escape(first[15].strip())}" data-en="Copy" data-zh="复制">{_t(zh, "复制", "Copy")}</button>
              </div>
            </div>
            <div class="kb-scrolly-context">
              <span class="kb-scrolly-caption" data-scrolly-caption>{html.escape(first[10])}</span>
              <span class="kb-scrolly-focus-pill" data-scrolly-focus>{html.escape(first_focus)}</span>
            </div>
            <div class="kb-scrolly-progress" aria-hidden="true">
              <div class="kb-scrolly-progress-bar" data-scrolly-progress></div>
            </div>
            <div class="kb-scrolly-dots" role="tablist" aria-label="{_t(zh, "步骤快速跳转", "Step quick jump")}">
              {"".join(scrolly_dots_html)}
            </div>
            <div class="kb-scrolly-frames">
              <div class="kb-scrolly-live" data-scrolly-live></div>
              {"".join(scrolly_frames_html)}
            </div>
            <div class="kb-scrolly-status">
              <span class="kb-scrolly-led" aria-hidden="true"></span>
              <code data-scrolly-status>{html.escape(first[11])}</code>
            </div>
          </div>
        </div>
      </div>
    </div>
  </section>"""


def _render_code_card(filename, badge, code, lang="k", zh=False):
    joined_rows = _render_code_rows(code, lang=lang)
    copy_lbl = _t(zh, "复制", "Copy")
    return (
        f'<div class="kb-code-window">'
        f'<div class="kb-code-head">'
        f'<div class="kb-code-file"><span class="kb-code-dots" aria-hidden="true"><i></i><i></i><i></i></span>'
        f'<span>{html.escape(filename)}</span></div>'
        f'<div class="kb-code-actions">'
        f'<span class="kb-code-badge">{html.escape(badge)}</span>'
        f'<button type="button" class="kb-code-copy" data-kb-copy="{html.escape(code.strip())}" '
        f'data-en="Copy" data-zh="复制">{copy_lbl}</button>'
        f'</div></div>'
        f'<pre class="kb-code-pre"><code class="kb-code-lines" data-lang="{lang}">{joined_rows}</code></pre>'
        f'</div>'
    )


def render_guide_bot(root, zh, is_home=True):
    return ""


def render_landing(root, zh):
    clone_cmd = "git clone --recursive https://github.com/kense-labs/kboot.git && cd kboot && make all"
    new_cmd = "./build/kboot new acme-billing && ./build/kboot make:aggregate billing Invoice"
    dev_cmd = "./build/kboot dev --dir examples/orders_api --port 8000 --workers 2 --proxy 8080"
    verify_cmd = "make verify && make test-kpm-race && make pure-k-check"

    docs_href = f"{root}docs/zh/index.html" if zh else f"{root}docs/index.html"
    qs_href = f"{root}docs/zh/quickstart.html" if zh else f"{root}docs/quickstart.html"
    stdlib_href = f"{root}docs/zh/stdlib/core-strings-collections.html" if zh else f"{root}docs/stdlib/core-strings-collections.html"
    fv_href = f"{root}docs/zh/formal-verification/safety-ladder-contracts.html" if zh else f"{root}docs/formal-verification/safety-ladder-contracts.html"
    kvk_href = f"{root}docs/zh/kboot-via-k/index.html" if zh else f"{root}docs/kboot-via-k/index.html"
    tut_href = f"{root}docs/zh/tutorial.html" if zh else f"{root}docs/tutorial.html"
    pkg_base = f"{root}docs/zh/packages/" if zh else f"{root}docs/packages/"
    bench_href = f"{root}docs/zh/benchmarks.html" if zh else f"{root}docs/benchmarks.html"
    diag_href = f"{root}docs/zh/diagrams.html" if zh else f"{root}docs/diagrams.html"
    ex_href = f"{root}docs/zh/examples.html" if zh else f"{root}docs/examples.html"
    ver_href = f"{root}docs/zh/verification.html" if zh else f"{root}docs/verification.html"
    arch_href = f"{root}docs/zh/architecture.html" if zh else f"{root}docs/architecture.html"

    # --- Hero code snippet (<= 62 chars/line, strict CQRS: thin controller -> @CommandHandler) ---
    hero_code = """import kboot.prelude;

@Command("orders.create")
struct CreateOrderCmd {
    @Required @Email email: u8[..127] = "",
    @Range(1, 100000000) amount_cents: i64 = 0,
}

@CommandHandler("orders.create")
async fn kboot_commands::execute(
    ctx: const AppCtx&, cmd: CreateOrderCmd
) -> OrderView, DomainError {
    using var tx = kboot_orm::tx_guard_begin(ctx.db);
    let err = persist_and_outbox(tx.db, cmd);
    if !err.is_ok() { return OrderView { .. }, err; }
    return to_view(cmd), kboot_orm::tx_guard_commit(tx);
}

@Post("/v1/orders")
@RequireRole("operator")
@Throttle(60, 60000)
async fn kboot_routes::create_order(
    ctx: const AppCtx&, req: Request&, resp: Response&
) {
    var cmd = CreateOrderCmd { .. };
    if !kboot_http::bind_and_validate(req, resp, cmd) {
        return;
    }
    let view, err =
        await kboot_ddd::dispatch_command<OrderView>(ctx, cmd);
    if !err.is_ok() { let _ = resp.error(err); return; }
    let _ = resp.json_struct(201, view);
}"""

    scrolly_html = render_scrolly_walkthrough(root, zh, embedded=False)
    rust_src_href = f"{root}benchmarks/rust_compare/src/main.rs.html"


    # --- All 13 Modular Subpackages (linking to grouped chapters) ---
    packages = [
        ("kboot", "core", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "Async-First prelude、HTTP/1.1 Keep-Alive + Gzip、@OnStart/@OnShutdown、@HealthCheck 与 TestApp。", "Async-First prelude, HTTP/1.1 Keep-Alive + Gzip, @OnStart/@OnShutdown, @HealthCheck & TestApp."),
         "serve_app · @OnStart · @HealthCheck"),
        ("kboot-config", "core", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "@Injectable 编译期 DI、@Timed/@AuditLog AOP、@ConfigProps、FeatureFlagSet 与 @OnStart。", "@Injectable compile-time DI, @Timed/@AuditLog AOP, @ConfigProps, FeatureFlags & @OnStart."),
         "@Injectable · @Timed · @ConfigProps"),
        ("kboot-ddd", "data", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "12 个领域/CQRS 装饰器、编译期 CQRS 总线（dispatch_command/query）、Money 与 UnitOfWork。", "12 DDD/CQRS decorators, compile-time CQRS bus (dispatch_command/query), Money & UnitOfWork."),
         "@CommandHandler · UoW"),
        ("kboot-orm", "data", _t(zh, "4 篇分组文档", "4 chapters"),
         _t(zh, "using var db/tx/lk RAII、PgAsyncTxGuard、pg_exec_params_async、PG16 TLS 1.3 与 FORCE RLS。", "using var db/tx/lk RAII, PgAsyncTxGuard, pg_exec_params_async, PG16 TLS 1.3 & FORCE RLS."),
         "PgAsyncTxGuard · PG TLS 1.3"),
        ("kboot-http", "web", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "异步优先 @Get/@Post、RFC 9457 ProblemDetail、AsyncSSE/Chunked、RFC 1952 Gzip 与 TLS 1.3。", "Async-First @Get/@Post, RFC 9457 ProblemDetail, AsyncSSE/Chunked, Gzip & TLS 1.3."),
         "@Get · ProblemDetail · Gzip"),
        ("kboot-auth", "web", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "纯 K Argon2id、RFC 6238 TOTP MFA（防重放）、Ed25519 + ES256 OIDC JWKS、checkfree ct_eq 与 PKCE。", "Pure-K Argon2id, RFC 6238 TOTP MFA, Ed25519 + ES256 OIDC JWKS, checkfree ct_eq & PKCE."),
         "Argon2id · TOTP · JWKS"),
        ("kboot-validation", "web", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "13 个字段装饰器、128B LUT、ValidationBag 422、三态 Patch<T>、@Sensitive 与防 SSRF。", "13 decorators, 128B LUT, ValidationBag 422, Patch<T>, @Sensitive & @PublicUrl."),
         "@Required · Patch<T>"),
        ("kboot-realtime", "web", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "RFC 6455 WebSocket、Origin 校验、WsHub 房间广播、PresenceRegistry、SSE 与 Redis RESP。", "RFC 6455 WS, Origin guard, WsHub, PresenceRegistry, SSE & pure-K Redis RESP."),
         "WsHub · Presence · SSE"),
        ("kboot-inertia", "web", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "Inertia v2 首屏水合、局部 Props 重载、表单错误回显与防开放重定向保护。", "Inertia v2 hydration, partial prop reloads, form errors & safe redirects."),
         "InertiaPage · Partial"),
        ("kboot-queue", "async", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "@Job 入队、有界并发 Worker 池优雅排空、lease_epoch 围栏、父子任务链、DLQ 与 @Scheduled。", "@Job, bounded WorkerPool drain, lease_epoch fencing, chains, batches, DLQ & @Scheduled."),
         "@Job · run_worker_pool"),
        ("kboot-workflow", "async", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "@WorkflowDef、记忆化 wf_step、零丢唤醒原子信号、持久化休眠与幂等逆序 Saga 补偿。", "@WorkflowDef, memoized wf_step, atomic signals, sleep & idempotent Saga."),
         "@WorkflowDef · wf_step"),
        ("kboot-mesh", "mesh", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "服务发现、TokenBucket、Full-Jitter 重试、异步 Bulkhead、熔断器、OTLP 与多算法 JWKS。", "Service discovery, TokenBucket, Full-Jitter retry, Bulkhead, CircuitBreaker & JWKS."),
         "TokenBucket · Bulkhead · CB"),
        ("kboot-cli", "mesh", _t(zh, "3 篇分组文档", "3 chapters"),
         _t(zh, "kboot doctor/new、7 个 DDD 代码生成器、kboot.dev.kcl 清单与多进程热重载代理。", "kboot doctor/new, 7 make:* generators, kboot.dev.kcl & hot-reload proxy."),
         "kboot dev · make:*"),
    ]

    pkg_cards_html = "".join(
        f'<a class="kb-pkg-card" href="{pkg_base}{name}.html" data-pkg-cat="{cat}">'
        f'<div class="kb-pkg-top"><strong>{html.escape(name)}</strong><span>{html.escape(layer)}</span></div>'
        f'<p>{html.escape(desc)}</p>'
        f'<code class="kb-pkg-api">{html.escape(api)}</code>'
        f'</a>'
        for name, cat, layer, desc, api in packages
    )

    # --- 4 Runnable Mini-Projects ---
    projects = [
        (
            "orders_api",
            _t(zh, "Orders API · 声明式 DDD 订单服务", "Orders API · Declarative DDD Service"),
            _t(zh, "完整演示 @Table / @Post / @RequireRole / @Throttle、聚合 CAS 乐观锁与 UnitOfWork 事务外箱。", "End-to-end @Table, @Post, @RequireRole, @Throttle, CAS optimistic locking, and transactional Outbox."),
            ["kboot-ddd", "kboot-orm", "kboot-http", "kboot-auth"],
            "cd examples/orders_api && k run main.k",
            f"{root}examples/orders_api/main.k.html",
        ),
        (
            "taskboard_realtime",
            _t(zh, "Realtime Taskboard · 实时协同看板", "Realtime Taskboard · Collaborative SPA"),
            _t(zh, "结合 Patch<T> 局部更新、@Sensitive 脱敏、Inertia v2 局部重载与 WsHub / PresenceRegistry 实时广播。", "Combines Patch<T>, @Sensitive redaction, Inertia v2 partial reloads, WsHub rooms & PresenceRegistry."),
            ["kboot-validation", "kboot-inertia", "kboot-realtime", "kboot-orm"],
            "cd examples/taskboard_realtime && k test --locked",
            f"{root}examples/taskboard_realtime/main.k.html",
        ),
        (
            "payout_saga",
            _t(zh, "Payout Saga · 支付工作流与幂等补偿", "Payout Saga · Durable Workflow & Mesh"),
            _t(zh, "覆盖 JWT 轮换与 API Key 鉴权、@Job 唯一去重链、@WorkflowDef 原子信号等待、Saga 补偿与熔断幂等。", "Covers JWT rotation, @Job chains, @WorkflowDef atomic signals, Saga compensation & CircuitBreaker."),
            ["kboot-workflow", "kboot-queue", "kboot-mesh", "kboot-auth"],
            "cd examples/payout_saga && k test --locked",
            f"{root}examples/payout_saga/main.k.html",
        ),
        (
            "saas_console",
            _t(zh, "SaaS Console · 密钥轮换、RBAC 与 Inertia v2", "SaaS Console · KeyRing, RBAC & Inertia v2"),
            _t(zh, "一站式演示 ConfigReport、JwtKeyRing 零停机轮换、PBKDF2/PKCE/RBAC、三态 Patch<T>、@PublicUrl 防 SSRF、CAS 乐观锁与 Inertia v2。", "Covers ConfigReport, JwtKeyRing rotation, PBKDF2/PKCE/RBAC, Patch<T>, @PublicUrl SSRF guard, CAS locking & Inertia v2."),
            ["kboot-auth", "kboot-inertia", "kboot-config", "kboot-validation"],
            "cd examples/saas_console && k test --locked",
            f"{root}examples/saas_console/main.k.html",
        ),
        (
            "kpm_cluster",
            _t(zh, "5-Process kpm Cluster · 真实多进程网格", "5-Process kpm Cluster · Live Mesh E2E"),
            _t(zh, "3×ledger + 2×gateway 真实操作系统进程集群，现场验证故障转移、熔断恢复与 6 场高并发竞态风暴。", "Live 3×ledger + 2×gateway OS-process cluster validating failover, circuit recovery & 6 race storms."),
            ["kboot-mesh", "kboot-cli", "kboot-orm", "TLA+"],
            "make test-kpm-race",
            f"{root}tests/kpm_cluster/ledger_svc.k.html",
        ),
    ]

    projects_html = "".join(
        f'<article class="kb-proj-card">'
        f'<div class="kb-proj-head"><h3>{html.escape(title)}</h3>'
        f'<div class="kb-proj-tags">{"".join(f"<span>{html.escape(tag)}</span>" for tag in tags)}</div></div>'
        f'<p>{html.escape(desc)}</p>'
        f'<div class="kb-proj-cmd"><code>$ {html.escape(cmd)}</code></div>'
        f'<div class="kb-proj-links">'
        f'<a href="{ex_href}">{_t(zh, "项目说明", "Project guide")} →</a>'
        f'<a href="{src_href}">{_t(zh, "浏览高亮源码", "View highlighted source")}</a>'
        f'</div></article>'
        for _pid, title, desc, tags, cmd, src_href in projects
    )

    tut_base = f"{root}docs/zh/tutorial/" if zh else f"{root}docs/tutorial/"
    curriculum = [
        (
            _t(zh, "第一篇 · 第 1–3 章", "Part I · Ch. 1–3"),
            _t(zh, "架构心智、HTTP 路由与 DDD 建模", "Mental Model, HTTP & DDD"),
            _t(zh, "掌握 5 大编译期命名空间、Prefix8 路由、JWT/RBAC、128B LUT 校验与防跨币种 Money / AggregateMeta。", "Master the 5 compile-time namespaces, Prefix8 routing, JWT/RBAC, LUT validation, Money & AggregateMeta."),
            f"{tut_base}ch01-mental-model.html",
        ),
        (
            _t(zh, "第二篇 · 第 4–6 章", "Part II · Ch. 4–6"),
            _t(zh, "ORM 事务外箱、可观测性与实时协同", "ORM Outbox, Telemetry & Realtime"),
            _t(zh, "落地 SQLite LRU / PG v3、CAS 乐观锁、事务外箱、自动脱敏日志、Prometheus 指标与 WebSocket + Inertia v2。", "Master SQLite LRU / PG v3, CAS locking, Outbox relays, redacted logs, Prometheus metrics & WS + Inertia v2."),
            f"{tut_base}ch04-orm-transactions.html",
        ),
        (
            _t(zh, "第三篇 · 第 7–9 章", "Part III · Ch. 7–9"),
            _t(zh, "持久化队列、Saga 工作流与微服务网格", "Queues, Saga Workflows & Mesh"),
            _t(zh, "构建 lease_epoch 围栏队列与父子链、记忆化工作流原子信号与逆序 Saga 补偿、以及 5 进程 kboot dev 网格集群。", "Build lease-fenced queues & chains, memoized Saga workflows with atomic signals, and 5-process kboot dev clusters."),
            f"{tut_base}ch07-queues-cron.html",
        ),
    ]

    curriculum_html = "".join(
        f'<a class="kb-stage-card" href="{href}">'
        f'<span class="kb-stage-kicker">{html.escape(kicker)}</span>'
        f'<h3>{html.escape(title)} <span aria-hidden="true">→</span></h3>'
        f'<p>{html.escape(desc)}</p></a>'
        for kicker, title, desc, href in curriculum
    )

    return f"""<div class="k-landing-page k-landing-clean kb-home">
  <!-- 1. Code-First Split Hero -->
  <section class="kb-hero k-bounds" aria-labelledby="kb-hero-title">
    <div class="kb-hero-grid">
      <div class="kb-hero-copy">
        <div class="kb-pill-note">
          <span class="kb-pill-dot" aria-hidden="true"></span>
          <span>{_t(zh, "100% 纯 K 异步优先全栈框架 · 13 子模块 · @Injectable DI · 34 套 TLA+ · KAct CI", "100% Pure K Async-First · 13 Modules · @Injectable DI · 34 TLA+ Specs · KAct CI")}</span>
        </div>
        <h1 id="kb-hero-title">{_t(zh, "异步优先、确定性释放的纯 K 全栈框架", "Async-first, deterministic Pure-K full-stack framework")}</h1>
        <p class="kb-hero-lead">{_t(zh, "KBoot 默认面向 async fn 与 using/dispose() 确定性资源管理（@Get / @Post / @AuthGuard / @Job / @WorkflowDef 默认异步，同步逃生口统一以 *Sync 结尾如 @GetSync），基于 task_scope 结构化并发将 HTTP/TLS 1.3、PG16 RLS、WebSocket、Inertia v2、Saga 工作流与微服务网格统一为单个原生二进制——零反射、零 GC 停顿。", "KBoot is Async-First and using/dispose()-First by default (@Get / @Post / @AuthGuard / @Job / @WorkflowDef target async fn; explicit sync escape hatches use *Sync such as @GetSync), unifying HTTP/TLS 1.3, PG16 RLS, WebSockets, Inertia v2, Saga workflows, and a service mesh over task_scope structured concurrency — zero reflection, zero GC pauses.")}</p>

        <div class="kb-hero-ctas">
          <a class="k-cover-btn k-cover-btn--primary" href="{qs_href}">{_t(zh, "10 分钟快速上手", "10-Min Quick Start")} <span aria-hidden="true">→</span></a>
          <a class="k-cover-btn k-cover-btn--secondary" href="{docs_href}">{_t(zh, "浏览文档总览", "Browse Docs")}</a>
          <a class="kb-text-cta" href="{stdlib_href}">{_t(zh, "K 标准库参考", "K Stdlib Reference")} <span aria-hidden="true">→</span></a>
        </div>

        <div class="k-cmd-dock kb-hero-dock" role="region" aria-label="{_t(zh, "快速命令", "Quick CLI commands")}">
          <div class="k-cmd-tabs" role="tablist">
            <button type="button" class="k-cmd-tab" aria-selected="true" data-cmd="{html.escape(clone_cmd)}">{_t(zh, "克隆并验证", "Clone & Test")}</button>
            <button type="button" class="k-cmd-tab" aria-selected="false" data-cmd="{html.escape(new_cmd)}">kboot new</button>
            <button type="button" class="k-cmd-tab" aria-selected="false" data-cmd="{html.escape(dev_cmd)}">kboot dev</button>
            <button type="button" class="k-cmd-tab" aria-selected="false" data-cmd="{html.escape(verify_cmd)}">TLA+ &amp; Race</button>
          </div>
          <div class="k-cmd-bar">
            <span class="k-cmd-prompt" aria-hidden="true">$</span>
            <code class="k-cmd-code" id="k-hero-cmd">{html.escape(clone_cmd)}</code>
            <button type="button" class="k-cmd-copy" id="k-hero-cmd-copy" data-en="Copy" data-zh="复制">{_t(zh, "复制", "Copy")}</button>
          </div>
        </div>
      </div>

      <div class="kb-hero-code">
        {_render_code_card("examples/orders_api/main.k", "Async-First · using RAII · 0 Reflection", hero_code, lang="k", zh=zh)}
      </div>
    </div>
  </section>

  <!-- 2. Scroll-Morphing Code Spotlight Walkthrough (klang FLIP Magic-Move aligned) -->
  {scrolly_html}

  <!-- 3. Head-to-Head All-Round Performance Comparison vs Rust's Fastest Stack -->
  <section class="k-section k-bounds kb-rust-bench" id="kb-rust-bench" aria-labelledby="kb-rust-bench-heading">
    <div class="k-section-head">
      <div>
        <h2 id="kb-rust-bench-heading">{_t(zh, "全方位正面实测：对比 Rust 最快全栈（Axum + Tokio + Ring + Matchit）", "Head-to-head against Rust's fastest stack (Axum + Tokio + Ring + Matchit)")}</h2>
        <p class="k-section-note">{_t(zh, "基于仓库内可复现基准套件 benchmarks/rust_compare/（Apple Silicon ARM64，Rust 开启 opt-level=3 + lto=fat + codegen-units=1 + target-cpu=native，搭配 axum 0.8.9、tokio 1.54.1、hyper 1.13.0、ring 0.17.14、matchit 0.8.4、httparse 1.10.1、serde_json 与无锁 thread_local! rusqlite）：覆盖 6 大维度 31 项实测全胜。", "Reproducible head-to-head suite in benchmarks/rust_compare/ (Apple Silicon ARM64, unhandicapped Rust with opt-level=3, fat-LTO, codegen-units=1, target-cpu=native using axum 0.8.9, tokio 1.54.1, hyper 1.13.0, ring 0.17.14, matchit 0.8.4, httparse 1.10.1, serde_json & zero-mutex thread_local! rusqlite): 31/31 clean sweep across all 6 dimensions.")}</p>
      </div>
      <a class="k-more-link" href="{bench_href}">{_t(zh, "查看完整 31 项基准报告", "Full 31-metric report")} <span aria-hidden="true">→</span></a>
    </div>

    <div class="k-metric-bento">
      <div class="k-metric-tile">
        <span class="k-serial">6 DIMENSIONS · CLEAN SWEEP</span>
        <strong class="k-metric-big">31<span>/31</span></strong>
        <p>{_t(zh, "跨 HTTP、路由、密码学、存储与体量全维度领先 Rust", "Wins across HTTP, routing, crypto, storage & footprint")}</p>
      </div>
      <div class="k-metric-tile">
        <span class="k-serial">HTTP/1.1 PIPELINE · VS AXUM</span>
        <strong class="k-metric-big">1.007<span>M/s</span></strong>
        <p>{_t(zh, "1.62x 领先 Axum+Tokio（P50 246 vs 404 µs）", "1.62x faster than Axum+Tokio (P50 246 vs 404 µs)")}</p>
      </div>
      <div class="k-metric-tile">
        <span class="k-serial">4T LOAD MEMORY · VS TOKIO</span>
        <strong class="k-metric-big">3.83<span>x</span></strong>
        <p>{_t(zh, "高并发内存更低（3.97 MB vs Rust 15.22 MB RSS）", "Lower RSS under 4T load (3.97 MB vs 15.22 MB)")}</p>
      </div>
      <div class="k-metric-tile">
        <span class="k-serial">SIZE &amp; VELOCITY · VS FAT-LTO</span>
        <strong class="k-metric-big">4.34<span>x</span></strong>
        <p>{_t(zh, "LTO 编译快 4.34x（1.19s vs 5.17s），体积小 3.79x（237 KB）", "4.34x faster LTO rebuilds & 3.79x smaller binary (237 KB)")}</p>
      </div>
    </div>

    <div class="k-bench-explorer">
      <div class="k-bench-bar-head">
        <div class="kb-rust-tabs" role="tablist" aria-label="{_t(zh, "切换对比维度", "Select benchmark dimension")}">
          <button type="button" class="kb-rust-tab" data-rust-dim="http" aria-pressed="true">{_t(zh, "真实 HTTP/1.1 压测 (8)", "Live HTTP/1.1 (8)")}</button>
          <button type="button" class="kb-rust-tab" data-rust-dim="parse" aria-pressed="false">{_t(zh, "路由 / 解析 / JSON (6)", "Route / Parse / JSON (6)")}</button>
          <button type="button" class="kb-rust-tab" data-rust-dim="crypto" aria-pressed="false">{_t(zh, "密码学与鉴权 (4)", "Crypto & Auth (4)")}</button>
          <button type="button" class="kb-rust-tab" data-rust-dim="storage" aria-pressed="false">{_t(zh, "存储 / 队列 / 实时 (6)", "Storage / Queue / RT (6)")}</button>
          <button type="button" class="kb-rust-tab" data-rust-dim="footprint" aria-pressed="false">{_t(zh, "体量、内存与编译 (5)", "Size, RAM & Build (5)")}</button>
        </div>
        <span class="k-bench-legend"><i></i>{_t(zh, "倍率 > 1.00x 表示 KBoot 更快 / 更省内存 / 更小体量（虚线为 Rust 基线）", "Ratio > 1.00x = KBoot faster / smaller / leaner (dashed line = Rust 1.00x)")}</span>
      </div>
      <div class="kb-rust-rows" id="kb-rust-rows"></div>
      <div class="kb-rust-footnote">
        <span>{_t(zh, "注：上述 31/31 全维度实测基于 KBoot v0.9.0 与同机 Rust release (fat-LTO) 基准套件；v1.0+ 已进一步将 packages/ 全面迁至 100% 纯 K（0 C/C++ 文件，~240 KB 单二进制），两种套件均保留在仓库内支持一键本地复现。", "Note: Full 31/31 head-to-head numbers are from KBoot v0.9.0 vs paired Rust release (fat-LTO) on Apple Silicon ARM64; v1.0+ moved packages/ to 100% Pure K (0 C/C++ files, ~240 KB stripped), with both suites reproducible locally.")}</span>
        <a class="kb-inline-link" href="{rust_src_href}">{_t(zh, "查看 Rust 对比基准源码", "Inspect Rust benchmark source")} <span aria-hidden="true">→</span></a>
      </div>
    </div>
  </section>

  <!-- 3. All 13 Modular Subpackages -->
  <section class="k-section k-bounds kb-packages" id="kb-packages" aria-labelledby="kb-packages-heading">
    <div class="k-section-head">
      <div>
        <h2 id="kb-packages-heading">{_t(zh, "13 个模块化子组件，40 篇细致分组文档", "13 modular subpackages, 40 grouped documentation chapters")}</h2>
        <p class="k-section-note">{_t(zh, "所有子包均为 100% 纯 K 源码并由 make pure-k-check 强制守护，每个子模块均配有 3–4 篇细分专题手册。", "Every crate is 100% Pure K enforced by make pure-k-check, documented across 3–4 dedicated chapters per module.")}</p>
      </div>
      <a class="k-more-link" href="{pkg_base}kboot.html">{_t(zh, "进入子模块手册", "Open module docs")} <span aria-hidden="true">→</span></a>
    </div>

    <div class="kb-filter-bar" role="tablist" aria-label="{_t(zh, "按分层筛选子组件", "Filter packages by layer")}">
      <button type="button" class="kb-filter-btn" data-pkg-filter="all" aria-pressed="true">{_t(zh, "全部 13 包", "All 13")}</button>
      <button type="button" class="kb-filter-btn" data-pkg-filter="core" aria-pressed="false">{_t(zh, "总装配与配置", "Core & Config")}</button>
      <button type="button" class="kb-filter-btn" data-pkg-filter="data" aria-pressed="false">{_t(zh, "DDD 与持久化", "DDD & Data")}</button>
      <button type="button" class="kb-filter-btn" data-pkg-filter="web" aria-pressed="false">{_t(zh, "Web、鉴权与实时", "Web, Auth & RT")}</button>
      <button type="button" class="kb-filter-btn" data-pkg-filter="async" aria-pressed="false">{_t(zh, "队列与工作流", "Queue & Saga")}</button>
      <button type="button" class="kb-filter-btn" data-pkg-filter="mesh" aria-pressed="false">{_t(zh, "微服务网格与 CLI", "Mesh & CLI")}</button>
    </div>

    <div class="kb-pkg-grid" id="kb-pkg-grid">
      {pkg_cards_html}
    </div>
  </section>

  <!-- 4. Runnable Mini-Projects & 9-Chapter Textbook -->
  <section class="k-section k-bounds kb-learn" id="kb-learn" aria-labelledby="kb-learn-heading">
    <div class="k-section-head">
      <div>
        <h2 id="kb-learn-heading">{_t(zh, "5 个可运行实战项目 + 9 章系统教材", "5 runnable mini-projects & a 9-chapter textbook")}</h2>
        <p class="k-section-note">{_t(zh, "每个项目均可直接 k test --locked 验证通过，并配合循序渐进的完整教材与语法高亮源码。", "Every sample project builds and passes k test --locked, paired with a progressive 9-chapter curriculum and highlighted source.")}</p>
      </div>
      <a class="k-more-link" href="{ex_href}">{_t(zh, "查看全部实战项目", "All example projects")} <span aria-hidden="true">→</span></a>
    </div>

    <div class="kb-proj-grid">
      {projects_html}
    </div>

    <div class="kb-curriculum">
      {curriculum_html}
    </div>
  </section>

  <!-- 5. Production Guarantees, Formal Proofs & Performance -->
  <section class="k-section k-bounds kb-proofs" id="kb-proofs" aria-labelledby="kb-proofs-heading">
    <div class="k-section-head">
      <div>
        <h2 id="kb-proofs-heading">{_t(zh, "原生数学形式化验证、34 套 TLA+ 与原生性能实测", "Native mathematical proofs, 34 TLA+ specs & native speed")}</h2>
        <p class="k-section-note">{_t(zh, "K 编译器零外部依赖内置数学证明器（k verify）+ 全 12 子包 38 个 checkfree fn 内核 + 34 套 TLC 2.19 TLA+ 规约，配合 Apple Silicon ARM64（-O3 --lto）下 16 项纯 K 基准。", "Zero-dependency built-in pure-K prover (k verify) + 38 checkfree fn kernels across all 12 crates + 34 TLC 2.19 TLA+ specs, alongside 16 Pure-K benchmarks with k build -O3 --lto.")}</p>
      </div>
      <a class="k-more-link" href="{bench_href}">{_t(zh, "查看全部 16 项基准", "Full benchmarks")} <span aria-hidden="true">→</span></a>
    </div>

    <div class="k-metric-bento">
      <div class="k-metric-tile">
        <strong class="k-metric-big">80.1<span>M/s</span></strong>
        <p>{_t(zh, "编译期 20 路由表零分配匹配", "Compile-time 20-route dispatch")}</p>
      </div>
      <div class="k-metric-tile">
        <strong class="k-metric-big">436.7<span>MB/s</span></strong>
        <p>{_t(zh, "100% 纯 K SHA-256 吞吐", "100% Pure-K SHA-256 throughput")}</p>
      </div>
      <div class="k-metric-tile">
        <strong class="k-metric-big">4.08<span>M/s</span></strong>
        <p>{_t(zh, "SQLite 64 槽 LRU 预编译查询", "SQLite 64-slot LRU queries")}</p>
      </div>
      <div class="k-metric-tile">
        <strong class="k-metric-big">240<span>KB</span></strong>
        <p>{_t(zh, "Strip 后单二进制体量（0 C/C++）", "Stripped binary (0 C/C++ files)")}</p>
      </div>
    </div>

    <div class="k-clean-pillars">
      <article class="k-pillar-card">
        <h3><a href="{fv_href}">{_t(zh, "K 原生数学形式化验证（k verify）", "Native Mathematical Proofs (k verify)")} <span aria-hidden="true">→</span></a></h3>
        <p>{_t(zh, "零外部依赖内置证明器：checkfree / abortfree / total / nowrap、requires/ensures、struct invariant、循环/递归归纳、零依赖有界浮点与三阶段门禁 + 38 个 KBoot checkfree 内核。", "Zero-dep built-in prover: checkfree/abortfree/total/nowrap, requires/ensures, struct invariants, Houdini loops, finite-float Real, 3-phase gate & 38 KBoot checkfree kernels.")}</p>
      </article>
      <article class="k-pillar-card">
        <h3><a href="{ver_href}">{_t(zh, "34 套 TLA+ 规约与 6 场竞态风暴", "34 TLA+ Specs & 6 Live Race Storms")} <span aria-hidden="true">→</span></a></h3>
        <p>{_t(zh, "源码精确行锚定 + 突变体杀伤证明 + 真实 5 进程 ./kpm 并发风暴实测，全部规约源码支持站内高亮直阅。", "Source-anchored TLC 2.19 proofs, mutant-killed invariants, and 5-process race tests with syntax-highlighted .tla source.")}</p>
      </article>
      <article class="k-pillar-card">
        <h3><a href="{bench_href}">{_t(zh, "16 项纯 K 基准与 7 张矢量图解", "16 Pure-K Benchmarks & 7 Diagrams")} <span aria-hidden="true">→</span></a></h3>
        <p>{_t(zh, "完整公开解析、路由、校验、JWT、SQLite LRU、队列与 WebSocket 实测吞吐，以及 macOS / Linux / Windows 二进制体积。", "Full methodology and numbers across HTTP, validation, JWT, SQLite LRU, queue, WebSockets, and cross-platform binary sizes.")}</p>
      </article>
    </div>
  </section>
</div>"""


def render_spec_open(zh):
    return '<section class="k-spec-section k-bounds" hidden aria-hidden="true">'


def render_spec_close():
    return "</section>"


def render_landing_footer(root, zh, source_rel):
    docs_home = f"{root}docs/zh/index.html" if zh else f"{root}docs/index.html"
    qs = f"{root}docs/zh/quickstart.html" if zh else f"{root}docs/quickstart.html"
    stdlib = f"{root}docs/zh/stdlib/core-strings-collections.html" if zh else f"{root}docs/stdlib/core-strings-collections.html"
    fv = f"{root}docs/zh/formal-verification/safety-ladder-contracts.html" if zh else f"{root}docs/formal-verification/safety-ladder-contracts.html"
    kvk = f"{root}docs/zh/kboot-via-k/index.html" if zh else f"{root}docs/kboot-via-k/index.html"
    tut = f"{root}docs/zh/tutorial.html" if zh else f"{root}docs/tutorial.html"
    pkgs = f"{root}docs/zh/packages/kboot.html" if zh else f"{root}docs/packages/kboot.html"
    diag = f"{root}docs/zh/diagrams.html" if zh else f"{root}docs/diagrams.html"
    ver = f"{root}docs/zh/verification.html" if zh else f"{root}docs/verification.html"
    bench = f"{root}docs/zh/benchmarks.html" if zh else f"{root}docs/benchmarks.html"
    ex = f"{root}docs/zh/examples.html" if zh else f"{root}docs/examples.html"
    return f"""<footer class="k-company-footer k-bounds">
  <div class="k-footer-card">
    <div class="k-footer-grid">
      <div class="k-footer-brand">
        <a class="k-footer-lockup" href="{root}{"README.zh-CN.html" if zh else "index.html"}">
          <svg width="22" height="22" viewBox="0 0 100 100" fill="none" aria-hidden="true">
            <defs>
              <clipPath id="kense-bars-footer">
                <path d="M42.2 12.8H48.4L62.2 31.1L56.7 36.3L38.1 16.9L41.4 13.4Z"/>
                <path d="M55.3 12.8H65.1L72.9 22.8L66.5 27.9L55.3 13.5Z"/>
                <path d="M71.8 12.8H84.1L76.5 18.9L71.8 12.8Z"/>
              </clipPath>
            </defs>
            <path fill="currentColor" d="M33.8 14.6V46.7L47.0 35.8L52.2 41.3L38.0 54.0H57.4L85.8 86.4H57.3L34.0 61.2V72.5L17.6 86.8H14.2V34.0Z"/>
            <g fill="currentColor">
              <path d="M42.2 12.8H48.4L62.2 31.1L56.7 36.3L38.1 16.9L41.4 13.4Z"/>
              <path d="M55.3 12.8H65.1L72.9 22.8L66.5 27.9L55.3 13.5Z"/>
              <path d="M71.8 12.8H84.1L76.5 18.9L71.8 12.8Z"/>
            </g>
            <path clip-path="url(#kense-bars-footer)" fill="#4D60FD" d="M36 11H86V14.2C83.2 14.2 81.8 14.8 79.8 14.5C77.5 14.1 76.2 13.0 74.0 15.2C71.8 17.4 69.2 17.0 66.8 15.7C64.2 14.4 62.2 16.2 60.0 20.1C57.6 24.0 54.4 16.4 50.8 17.2C47.5 17.9 45.2 21.2 41.8 21.1C39.2 21.0 37.2 18.2 36 16.5Z"/>
          </svg>
          <span>KBoot</span>
        </a>
        <p>{_t(zh, "100% 纯 K 全栈 DDD、Web 与微服务框架，零 C/C++ 胶水，经 TLA+ 形式化验证。", "100% Pure-K full-stack DDD, web, and microservices framework with TLA+ verification.")}</p>
      </div>
      <div class="k-footer-col">
        <h3>{_t(zh, "文档与教材", "Docs & Learn")}</h3>
        <ul>
          <li><a href="{docs_home}">{_t(zh, "文档总览", "Documentation Index")}</a></li>
          <li><a href="{qs}">{_t(zh, "10 分钟快速上手", "10-Min Quick Start")}</a></li>
          <li><a href="{stdlib}">{_t(zh, "K 标准库参考", "K Standard Library")}</a></li>
          <li><a href="{tut}">{_t(zh, "9 章完整教材", "9-Chapter Textbook")}</a></li>
          <li><a href="{kvk}">{_t(zh, "《KBoot via K》（进阶）", "KBoot via K (Advanced)")}</a></li>
        </ul>
      </div>
      <div class="k-footer-col">
        <h3>{_t(zh, "组件与实战", "Packages & Code")}</h3>
        <ul>
          <li><a href="{pkgs}">{_t(zh, "13 子模块 40 篇文档", "13 Modules · 40 Chapters")}</a></li>
          <li><a href="{ex}">{_t(zh, "5 个可运行实战项目", "5 Mini-Projects")}</a></li>
          <li><a href="{diag}">{_t(zh, "7 张架构图解", "7 System Diagrams")}</a></li>
        </ul>
      </div>
      <div class="k-footer-col">
        <h3>{_t(zh, "验证与源码", "Proofs & Source")}</h3>
        <ul>
          <li><a href="{fv}">{_t(zh, "原生数学形式化验证", "Native Formal Verification")}</a></li>
          <li><a href="{ver}">{_t(zh, "34 套 TLA+ 与竞态压测", "34 TLA+ & Race Suite")}</a></li>
          <li><a href="{bench}">{_t(zh, "16 项纯 K 基准", "16 Pure-K Benchmarks")}</a></li>
          <li><a href="https://github.com/kense-labs/kboot">GitHub · kense-labs/kboot</a></li>
        </ul>
      </div>
    </div>
    <div class="k-footer-legal">
      <span>© KBoot · MIT License</span>
      <a href="{docs_home}">{_t(zh, "KBoot 官方文档", "KBoot Documentation")}</a>
    </div>
  </div>
</footer>"""
