#!/usr/bin/env python3
"""Generate crisp bilingual (EN / 简体中文) KBoot architecture SVGs matching klang's KUI palette."""
import html
import os

HERE = os.path.dirname(os.path.abspath(__file__))
SVG_EN = os.path.join(HERE, "svg")
SVG_ZH = os.path.join(HERE, "svg", "zh")

BG = "#F8F6F0"
CARD = "#FDFCF9"
BORDER = "#D4CDC0"
INK = "#141413"
MUTED = "#645F56"
ACCENT = "#394DF2"
LIGHT = "#FDFCF9"


def esc(s):
    return html.escape(s, quote=True)


def svg_wrap(w, h, title, desc, body):
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}" '
        'role="img" aria-labelledby="title description">\n'
        f'  <title id="title">{esc(title)}</title>\n'
        f'  <desc id="description">{esc(desc)}</desc>\n'
        f'  <rect width="{w}" height="{h}" rx="14" fill="{BG}"/>\n'
        '  <g font-family="Menlo, SFMono-Regular, Consolas, -apple-system, PingFang SC, sans-serif">\n'
        f'{body}'
        '  </g>\n'
        '</svg>\n'
    )


def header(title, subtitle, w=1000):
    return (
        f'    <rect x="36" y="24" width="{w - 72}" height="42" rx="8" fill="{INK}" stroke="none"/>\n'
        f'    <text x="54" y="51" fill="{LIGHT}" font-size="19" text-anchor="start" font-weight="700">{esc(title)}</text>\n'
        f'    <text x="36" y="90" fill="{MUTED}" font-size="14.5" text-anchor="start">{esc(subtitle)}</text>\n'
    )


def footer_banner(y, text, w=1000):
    return (
        f'    <rect x="36" y="{y}" width="{w - 72}" height="38" rx="8" fill="{ACCENT}" stroke="none"/>\n'
        f'    <text x="{w / 2:.1f}" y="{y + 24}" fill="{LIGHT}" font-size="14" text-anchor="middle" font-weight="600">{esc(text)}</text>\n'
    )


def box(x, y, w, h, title, lines=(), fill=CARD, stroke=BORDER, title_fill=INK, sub_fill=MUTED, title_size=15):
    cx = x + w / 2.0
    n = 1 + len(lines)
    top = y + (h - (n * 20)) / 2.0 + 15
    parts = [
        f'    <g>',
        f'      <rect x="{x}" y="{y}" width="{w}" height="{h}" rx="8" fill="{fill}" stroke="{stroke}" stroke-width="1.2"/>',
        f'      <text x="{cx:.1f}" y="{top:.1f}" fill="{title_fill}" font-size="{title_size}" text-anchor="middle" font-weight="700">{esc(title)}</text>',
    ]
    for i, ln in enumerate(lines):
        parts.append(
            f'      <text x="{cx:.1f}" y="{top + 21 * (i + 1):.1f}" fill="{sub_fill}" font-size="12.5" text-anchor="middle">{esc(ln)}</text>'
        )
    parts.append('    </g>')
    return "\n".join(parts) + "\n"


def arrow_v(x, y1, y2, color=INK, dashed=False):
    dash = ' stroke-dasharray="7 5"' if dashed else ""
    d = 1 if y2 > y1 else -1
    ay = y2 - 7 * d
    return (
        f'    <path d="M{x} {y1}V{y2}" fill="none" stroke="{color}" stroke-width="1.6" stroke-linecap="round"{dash}/>\n'
        f'    <polyline points="{x - 4},{ay} {x},{y2} {x + 4},{ay}" fill="none" stroke="{color}" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/>\n'
    )


def arrow_h(x1, x2, y, color=INK, dashed=False):
    dash = ' stroke-dasharray="7 5"' if dashed else ""
    d = 1 if x2 > x1 else -1
    ax = x2 - 7 * d
    return (
        f'    <path d="M{x1} {y}H{x2}" fill="none" stroke="{color}" stroke-width="1.6" stroke-linecap="round"{dash}/>\n'
        f'    <polyline points="{ax},{y - 4} {x2},{y} {ax},{y + 4}" fill="none" stroke="{color}" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/>\n'
    )


def diagram_layered(zh):
    t = "KBOOT · 13 包无环分层架构与四层 DDD 内核" if zh else "KBOOT · 13-PACKAGE ACYCLIC ARCHITECTURE"
    sub = "100% 纯 K 源码 · kboot-ddd 与 kboot-config 零内部依赖托底，严格单向向上装配" if zh else "100% Pure-K monorepo · zero-dep DDD & Config kernel composing strictly upward"
    body = header(t, sub)
    # Layer 4: Umbrella + CLI
    body += box(36, 114, 608, 76, "kboot (Umbrella & kboot.prelude)" if not zh else "kboot 总装配包与 kboot.prelude",
                ("bootstrap_app · serve_app · maintenance_tick · unqualified decorators",) if not zh else ("bootstrap_app · serve_app · maintenance_tick · 无前缀装饰器导入",),
                fill=INK, stroke=INK, title_fill=LIGHT, sub_fill="#D4CDC0")
    body += box(664, 114, 300, 76, "kboot-cli",
                ("kboot dev (kpm) · proxy · make:* · doctor",) if not zh else ("kboot dev 热重载 · 代理 · DDD 生成器 · doctor",),
                stroke=ACCENT)
    body += arrow_v(340, 190, 218)
    body += arrow_v(814, 190, 218, ACCENT, dashed=True)

    # Layer 3: Mesh + Inertia + Realtime
    body += box(36, 218, 300, 88, "kboot-mesh",
                ("@Service · ServiceRegistry", "CircuitBreaker · Idempotency · Relay") if not zh else ("@Service · 租约服务发现", "熔断器 · 跨进程幂等 · 签名中继"), stroke=ACCENT)
    body += box(350, 218, 300, 88, "kboot-inertia",
                ("Inertia.js v2 SPA protocol", "X-Inertia · 409 reload · Partial-Data") if not zh else ("Inertia.js v2 服务端协议", "X-Inertia · 409 版本刷新 · 局部重载"))
    body += box(664, 218, 300, 88, "kboot-realtime",
                ("RFC 6455 WebSocket · WsHub", "PresenceRegistry · Redis RESP2 · WakeHub") if not zh else ("RFC 6455 WebSocket · WsHub 房间", "在线状态 · Redis RESP2 · WakeHub SSE"))
    body += arrow_v(186, 306, 336)
    body += arrow_v(500, 306, 336)
    body += arrow_v(814, 306, 336)

    # Layer 2: HTTP + Queue + Workflow
    body += box(36, 336, 300, 96, "kboot-http",
                ("HTTP/1.1 Keep-Alive Reactor (512 conn)", "@Get/@Post/@RequireRole/@Throttle", "OpenAPI 3.1 · ETag 304 · OWASP") if not zh else ("HTTP/1.1 Keep-Alive Reactor", "@Get/@Post/@RequireRole/@Throttle", "OpenAPI 3.1 · ETag 304 · OWASP 安全头"), stroke=INK)
    body += box(350, 336, 300, 96, "kboot-queue",
                ("@Job · @Scheduled 5-field Cron", "lease_epoch fencing · Chains · Batches", "DLQ replay · TLA+ verified") if not zh else ("@Job · @Scheduled 五字段 Cron", "lease_epoch 围栏 · 任务链 · 批次", "死信重放 · TLA+ 形式化验证"))
    body += box(664, 336, 300, 96, "kboot-workflow",
                ("@WorkflowDef · memoized wf_step", "Atomic BEGIN IMMEDIATE signals", "Durable sleep · Saga compensation") if not zh else ("@WorkflowDef · 记忆化 wf_step", "BEGIN IMMEDIATE 原子信号唤醒", "持久化休眠 · Saga 补偿保护"))
    body += arrow_v(186, 432, 462)
    body += arrow_v(500, 432, 462)
    body += arrow_v(814, 432, 462)

    # Layer 1: Auth + Validation + ORM
    body += box(36, 462, 300, 96, "kboot-auth",
                ("Pure-K SHA-256 · HMAC · PBKDF2", "HS256 JWT + rotation · API Keys", "OAuth 2.1 PKCE · Signed URL · RBAC") if not zh else ("纯 K SHA-256 · HMAC · PBKDF2", "HS256 JWT 密钥轮换 · API Key 哈希", "OAuth 2.1 PKCE · 签名 URL · RBAC"))
    body += box(350, 462, 300, 96, "kboot-validation",
                ("128B ASCII LUT · const for fields<T>", "@Required/@Email/@PublicUrl/@Sensitive", "JSON/Form codec · Patch<T> · RFC 422") if not zh else ("128B 位掩码 LUT · 零宏 fields<T>", "@Required/@Email/@PublicUrl/@Sensitive", "JSON/表单编解码 · Patch<T> · 422 错误包"))
    body += box(664, 462, 300, 96, "kboot-orm",
                ('extern "sqlite3" (256 pool, 64 LRU)', "Pure-K PG v3 · @Table · Savepoints", "Outbox Relay · TTL Cache · DistLock") if not zh else ('直连 extern "sqlite3" + 纯 K PG v3', "256 连接池 · 64 槽 LRU · Savepoint", "事务外箱 · TTL 缓存 · 租约分布式锁"), stroke=ACCENT)
    body += arrow_v(260, 558, 586)
    body += arrow_v(740, 558, 586)

    # Layer 0: Zero-Dep Foundation
    body += box(36, 586, 454, 82, "kboot-ddd  (Zero Internal Deps)" if not zh else "kboot-ddd（零内部依赖内核）",
                ("@BoundedContext · @Aggregate · @Entity · @ValueObject", "Checked Money · AggregateMeta CAS · UnitOfWork · Policy") if not zh else ("@BoundedContext · @Aggregate · @Entity · @ValueObject", "防溢出 Money · AggregateMeta 乐观锁 · UnitOfWork · Policy"), stroke=INK)
    body += box(510, 586, 454, 82, "kboot-config  (Zero Internal Deps)" if not zh else "kboot-config（零内部依赖内核）",
                (".env + OS env · Fail-Fast ConfigReport · Redacting JSON Log", "O(1) Prometheus Metrics · 8-Bucket Histogram · @Traced") if not zh else (".env + 环境变量分层 · Fail-Fast 启动校验 · 脱敏 JSON 日志", "O(1) Prometheus 指标 · 8 桶直方图 · @Traced AOP"), stroke=INK)

    foot = "12 个独立公开子仓库 + 1 个总装配包 · make pure-k-check 强制 0 个 C/C++ 文件 · 无环依赖" if zh else "12 independent sub-repos + umbrella crate · 0 C/C++ files enforced · strict acyclic DAG"
    body += footer_banner(686, foot)
    return svg_wrap(1000, 744, t, sub, body)


def diagram_namespaces(zh):
    t = "KBOOT · 编译期约定命名空间与零反射展开" if zh else "KBOOT · COMPILE-TIME CONVENTION NAMESPACES"
    sub = "一行 import kboot.prelude; 解锁无前缀装饰器，由 K 编译器 const for 静态展开为原生机器码" if zh else "One `import kboot.prelude;` expands routes, models, events, jobs & workflows at compile time"
    body = header(t, sub)

    body += box(36, 114, 928, 66,
                "import kboot.prelude;  —  Unqualified Type Aliases Preserving Nominal Decorator Identity" if not zh else "import kboot.prelude;  ——  保留装饰器名义身份的无前缀类型别名",
                ("@Get/@Post · @Table/@Column · @Aggregate/@EventListener · @Required/@Sensitive · @Job/@Scheduled · @WorkflowDef · @Service · @Traced",),
                fill=INK, stroke=INK, title_fill=LIGHT, sub_fill="#D4CDC0")
    for x in (122, 311, 500, 689, 878):
        body += arrow_v(x, 180, 214)

    cols = [
        ("kboot_models", "@Table · @Column\n@PrimaryKey · @Indexed", "bootstrap_app(db)\nauto-DDL & indexes", "bootstrap_app(db)\n自动建表与索引"),
        ("kboot_routes", "@Get/@Post/@Delete\n@RequireRole · @Throttle", "3-pass specificity\n& OpenAPI 3.1.0", "三遍特异性排序\n自动生成 OpenAPI"),
        ("kboot_listeners", '@EventListener("...")\n@EventListener("*")', "uow_dispatch_listeners\npost-commit fan-out", "UoW 提交后\n精确 + 通配扇出"),
        ("kboot_jobs", "@Job(queue, retries)\n@Scheduled(cron, name)", "run_worker_once &\ntick_scheduled_jobs", "自动发现 Worker\n与分钟去重 Cron"),
        ("kboot_workflows", "@WorkflowDef(name, v)\n+ @Traced AOP wrap", "dispatch_workflow\nzero-overhead wrap", "持久化工作流分发\n零开销 AOP 切面"),
    ]
    for i, (ns, decs, en_eff, zh_eff) in enumerate(cols):
        x = 36 + i * 189
        d1, d2 = decs.split("\n")
        e1, e2 = (zh_eff if zh else en_eff).split("\n")
        body += box(x, 214, 173, 128, ns, (d1, d2, "↓", e1, e2), stroke=ACCENT if i == 1 else BORDER, title_size=14)
        body += arrow_v(x + 86, 342, 382)

    body += box(36, 382, 928, 120,
                "K Compiler Static Expansion: const for <Name, Fn, Meta> in decorated<D, namespace ...>" if not zh else "K 编译器静态展开：const for <Name, Fn, Meta> in decorated<D, namespace ...>",
                ("• Zero runtime reflection tables, zero dynamic class scanning, zero reflection memory tax",
                 "• Type-checked handler signatures, fields<T> JSON/Form codecs & 128B ASCII LUT validators",
                 "• Compiles through Clang -O3 --lto --cpu=native into ~240–484 KB standalone binaries") if not zh else (
                 "• 零运行时反射表、零注解扫描开销、零反射元数据内存税",
                 "• 编译期校验所有路由/事件/任务签名，基于 fields<T> 与 128B LUT 生成零宏编解码与校验器",
                 "• 经 Clang -O3 --lto --cpu=native 生成 ~240–484 KB 单一原生可执行文件"),
                stroke=INK)

    body += arrow_v(260, 502, 536)
    body += arrow_v(500, 502, 536, ACCENT)
    body += arrow_v(740, 502, 536)

    body += box(36, 536, 290, 76, "Built-In Diagnostics" if not zh else "开箱即用内建端点",
                ("/health · /ready · /metrics", "/openapi.json · /_routes"))
    body += box(355, 536, 290, 76, "Single-Call Runtime" if not zh else "单函数声明式启动",
                ("kboot::bootstrap_app(db)", "kboot::serve_app(app, db, ctx, ...)"), stroke=ACCENT)
    body += box(674, 536, 290, 76, "Deterministic Footprint" if not zh else "确定性系统体量",
                ("macOS ~240 KB · Linux ~285 KB", "Windows ~484 KB · 0 GC pauses") if not zh else ("macOS ~240 KB · Linux ~285 KB", "Windows ~484 KB · 零 GC 停顿"))

    foot = "所有约定命名空间在编译期完全静态求值 —— 错误的路由签名或字段类型在构建阶段即刻暴露" if zh else "All 5 convention namespaces resolve statically at compile time — zero runtime reflection"
    body += footer_banner(632, foot)
    return svg_wrap(1000, 690, t, sub, body)


def diagram_reactor(zh):
    t = "KBOOT · 纯 K HTTP/1.1 Keep-Alive Reactor 请求管线" if zh else "KBOOT · PURE-K HTTP/1.1 KEEP-ALIVE REACTOR PIPELINE"
    sub = "单遍直偏移解析 · 512 并发持久连接 · 流水线局部缓冲防走私 · 64 槽 LRU 预编译缓存" if zh else "Single-pass parser · 512 Keep-Alive peers · partial-arena smuggling guard · 64-slot LRU SQLite cache"
    body = header(t, sub)

    steps = [
        ("1. TCP Reactor", "std::net · 512 peers\nidle eviction · pipeline", "1. TCP Reactor", "std::net · 512 连接\n空闲回收 · 流水线"),
        ("2. HTTP/1.1 Parse", "7.43M ops/s single-pass\nchunked · multipart", "2. HTTP/1.1 解析", "7.43M ops/s 单遍解析\n分块传输 · Multipart"),
        ("3. Route & Guard", "Prefix8 80.13M ops/s\n@Middleware · JWT · 429", "3. 路由与守卫", "Prefix8 80.13M ops/s\n中间件 · JWT · 限流"),
        ("4. Bind & Validate", "128B LUT 32.11M ops/s\nfields<T> · RFC 422", "4. 绑定与校验", "128B LUT 32.11M ops/s\nfields<T> · 422 错误包"),
    ]
    for i, (et, ed, zt, zd) in enumerate(steps):
        x = 36 + i * 236
        l1, l2 = (zd if zh else ed).split("\n")
        body += box(x, 122, 212, 92, zt if zh else et, (l1, l2), stroke=ACCENT if i == 2 else BORDER)
        if i < 3:
            body += arrow_h(x + 212, x + 236, 168)

    body += arrow_v(850, 214, 260)

    # Second row (right to left flow or structured blocks)
    body += box(518, 260, 446, 118,
                "5. Domain Handler + UnitOfWork + kboot-orm" if not zh else "5. 领域处理器 + UnitOfWork + kboot-orm",
                ("• db.transaction() { insert_model + flush_uow_outbox }",
                 "• 256-conn SQLite pool · 64-slot LRU stmt cache (4.08M qps)",
                 "• Automatic SQLITE_BUSY retry · Savepoints · PG v3 wire") if not zh else (
                 "• db.transaction() { insert_model + flush_uow_outbox }",
                 "• 256 连接池 · 每连接 64 槽 LRU 预编译缓存 (4.08M qps)",
                 "• 自动 SQLITE_BUSY 退避重试 · 嵌套 Savepoint · PG v3 协议"),
                stroke=INK)

    body += arrow_h(518, 482, 319)

    body += box(36, 260, 446, 118,
                "6. Response, Caching, Security & Telemetry" if not zh else "6. 响应序列化、缓存、安全头与可观测性",
                ("• resp_json_struct<T> (@Sensitive masked, @JsonIgnore dropped)",
                 "• RFC 9110 weak ETag 304 · 405 + Allow · OWASP headers",
                 "• O(1) Prometheus Metrics (202M ops/s) & 8-bucket Histogram") if not zh else (
                 "• resp_json_struct<T>（自动脱敏 @Sensitive、跳过 @JsonIgnore）",
                 "• RFC 9110 弱 ETag 304 · 405 + Allow · OWASP 安全头",
                 "• O(1) Prometheus 指标（202M ops/s）与 8 桶延迟直方图"),
                stroke=ACCENT)

    body += arrow_v(259, 378, 418, ACCENT, dashed=True)
    body += arrow_v(741, 378, 418, INK, dashed=True)

    body += box(36, 418, 446, 108,
                "Realtime & SPA Upgrades" if not zh else "实时通道与全栈 SPA 升级",
                ("• Detach socket for RFC 6455 WebSocket -> WsHub rooms",
                 "• SSE streaming via WakeHub fixed-ring fan-out (78.7M ops/s)",
                 "• Inertia.js v2 HTML shell / X-Inertia JSON / 409 reload") if not zh else (
                 "• 连接无缝移交 RFC 6455 WebSocket -> WsHub 房间广播",
                 "• WakeHub 定长环形缓冲 SSE 扇出（78.74M ops/s）",
                 "• Inertia.js v2 HTML 外壳 / X-Inertia 局部 JSON / 409 重载"))

    body += box(518, 418, 446, 108,
                "Periodic Maintenance Tick (serve_app)" if not zh else "周期运维时钟（serve_app 内置）",
                ("• reclaim_expired_leases (Queue) + outbox_reclaim_expired",
                 "• wf_wake_due_sleepers + cache_prune_expired",
                 "• tick_scheduled_jobs (Cron) + run_worker_once") if not zh else (
                 "• 回收过期任务租约（Queue）与过期外箱租约（Outbox）",
                 "• 唤醒到期持久化休眠工作流 + 清理过期 TTL 缓存",
                 "• 分钟去重 Cron 调度 + 自动认领执行 @Job 任务"))

    foot = "单二进制内建完整 Web + API + 实时 + 后台运维闭环 · 零外部网关或反射容器依赖" if zh else "Complete Web + API + Realtime + Maintenance loop inside one zero-GC native binary"
    body += footer_banner(554, foot)
    return svg_wrap(1000, 612, t, sub, body)


def diagram_uow_outbox(zh):
    t = "KBOOT · DDD 乐观锁 CAS、UnitOfWork 与事务外箱一致性" if zh else "KBOOT · DDD CAS LOCKING, UNIT OF WORK & TRANSACTIONAL OUTBOX"
    sub = "由 OptimisticLock.tla 与 OutboxRelay.tla 形式化证明：零更新丢失、零幻影事件、零重复发布" if zh else "Formally verified by OptimisticLock.tla & OutboxRelay.tla: 0 lost updates, 0 phantom events"
    body = header(t, sub)

    body += box(36, 118, 286, 116, "1. Aggregate Reconstitute" if not zh else "1. 聚合根重建与业务不变式",
                ("meta = aggregate_reconstitute(id, v)", "Enforce Money & @Policy rules", "aggregate_touch(meta) -> v + 1") if not zh else ("加载当前版本 loaded_version = v", "校验防溢出 Money 与 @Policy 规则", "aggregate_touch(meta) -> v + 1"))
    body += arrow_h(322, 356, 176)
    body += box(356, 118, 288, 116, "2. EventCollector + UoW" if not zh else "2. EventCollector 收集与 UoW 暂存",
                ("collector_record(events, type, ...)", "uow_stage_events(uow, events)", "Holds staged events in memory") if not zh else ("collector_record 记录领域事件", "uow_stage_events 暂存至工作单元", "提交前对外完全不可见"))
    body += arrow_h(644, 678, 176)
    body += box(678, 118, 286, 116, "3. Single ACID Transaction" if not zh else "3. 单一 ACID 数据库事务",
                ("UPDATE ... WHERE version = v", "0 rows -> HTTP 409 Conflict!", "flush_uow_outbox(db, uow)") if not zh else ("CAS: WHERE id=? AND version=v", "影响 0 行 -> 返回 HTTP 409 冲突", "同事务写入 _kboot_outbox 表"),
                fill=INK, stroke=INK, title_fill=LIGHT, sub_fill="#D4CDC0")

    body += arrow_v(821, 234, 276)
    body += arrow_v(500, 234, 276, ACCENT, dashed=True)

    body += box(36, 276, 446, 120,
                "In-Process Fan-Out (Post-Commit Only)" if not zh else "进程内领域事件扇出（仅 COMMIT 后触发）",
                ("• uow_commit(uow) -> uow_dispatch_listeners(uow, ctx)",
                 '• Exact @EventListener("order.created") + wildcard "*"',
                 "• DB rollback -> uow_rollback(uow): 0 phantom dispatches") if not zh else (
                 "• DB COMMIT 成功后执行 uow_commit + uow_dispatch_listeners",
                 '• 精确匹配 @EventListener("order.created") 与通配 "*"',
                 "• 事务回滚时 uow_rollback：严格保证零幻影触发"))

    body += box(518, 276, 446, 120,
                "Outbox Relay Workers (Lease-Fenced)" if not zh else "多进程 Outbox 中继器（租约围栏保护）",
                ("• outbox_claim_next -> monotonic lease_epoch += 1",
                 "• Crashed relayer -> outbox_reclaim_expired re-queues",
                 "• Stale relayer mark_published rejected by epoch check") if not zh else (
                 "• outbox_claim_next 原子认领并递增 lease_epoch",
                 "• 中继崩溃过期 -> outbox_reclaim_expired 自动回收",
                 "• 僵尸中继携带旧 epoch 标记发布被数据库直接拒绝"),
                stroke=ACCENT)

    body += arrow_v(741, 396, 434, ACCENT)

    body += box(36, 434, 928, 94,
                "Cross-Service Delivery: HMAC-SHA256 Signed Webhook + Consumer Inbox (IdempotencyInbox.tla)" if not zh else "跨服务可靠投递：HMAC-SHA256 签名 Webhook + 消费端收件箱（IdempotencyInbox.tla）",
                ("mesh_relay_outbox_once signs (event_id + payload) with HMAC-SHA256 -> downstream verifies signature (401 on tamper)",
                 "and deduplicates via _kboot_webhook_inbox PRIMARY KEY(event_id) for exact-once cross-process processing.") if not zh else (
                 "mesh_relay_outbox_once 使用 HMAC-SHA256 对 (event_id + payload) 签名 -> 下游验签（篡改直接 401 拒绝）",
                 "并通过 _kboot_webhook_inbox 唯一主键去重，30 倍重放风暴下严格保证精确一次消费。"),
                stroke=INK)

    foot = "已通过 3 进程 60 并发扣款风暴（0 更新丢失）与双中继 30× 重复投递风暴（精确 1-to-1）实测" if zh else "Verified under 60-way 3-process CAS debit storm (0 lost updates) & 30x webhook replay storm"
    body += footer_banner(550, foot)
    return svg_wrap(1000, 608, t, sub, body)


def diagram_queue_workflow(zh):
    t = "KBOOT · 持久化任务队列与检查点工作流 / SAGA 引擎" if zh else "KBOOT · LEASE-FENCED QUEUE & DURABLE WORKFLOW / SAGA ENGINE"
    sub = "由 JobQueueLease.tla · JobChainHandoff.tla · WorkflowSignal.tla 三重形式化模型检验保护" if zh else "Verified by JobQueueLease.tla, JobChainHandoff.tla & WorkflowSignal.tla (100% action coverage)"
    body = header(t, sub)

    # Left column: Queue
    body += f'    <rect x="36" y="116" width="452" height="444" rx="10" fill="{CARD}" stroke="{INK}" stroke-width="1.2"/>\n'
    body += f'    <text x="56" y="146" fill="{INK}" font-size="16" font-weight="700">{esc("kboot-queue（租约围栏任务队列）" if zh else "kboot-queue (Lease-Fenced Job Queue)")}</text>\n'
    body += box(56, 162, 412, 74, "Enqueue & Dedup" if not zh else "幂等入队与链式编排",
                ("enqueue_unique(idempotency_key) · batch_create", "enqueue_chain_next -> child stays 'waiting_chain'") if not zh else ("enqueue_unique 唯一键去重 · batch_create 批次", "enqueue_chain_next -> 子任务保持 waiting_chain"))
    body += arrow_v(262, 236, 260)
    body += box(56, 260, 412, 84, "Monotonic lease_epoch Claim" if not zh else "单调 lease_epoch 租约认领",
                ("claim_next_with_lease increments lease_epoch", "Crash -> reclaim_expired_leases returns to pending", "Stale worker ACK/Fail rejected with HTTP 409") if not zh else ("claim_next_with_lease 原子认领并递增 lease_epoch", "Worker 崩溃 -> 租约过期自动回收重入 pending", "过期 Worker 延迟 ACK/Fail 被 409 严格拒绝"), stroke=ACCENT)
    body += arrow_v(262, 344, 368)
    body += box(56, 368, 412, 84, "Atomic Handoff, Backoff & DLQ" if not zh else "父子原子交接、退避重试与死信重放",
                ("Parent complete -> child waiting_chain -> pending", "Exponential backoff -> dead_letter -> replay", "@Scheduled 5-field Cron (minute-deduplicated)") if not zh else ("父任务完成 -> 子任务原子转 pending（失败则级联）", "指数退避 -> dead_letter 死信 -> 手动一键重放", "@Scheduled 五字段 Cron 按分钟原子去重"))
    body += box(56, 468, 412, 74, "Compile-Time Discovery" if not zh else "编译期自动发现",
                ("namespace kboot_jobs: @Job & @Scheduled", "run_worker_once + tick_scheduled_jobs"), fill=INK, stroke=INK, title_fill=LIGHT, sub_fill="#D4CDC0")

    # Right column: Workflow
    body += f'    <rect x="512" y="116" width="452" height="444" rx="10" fill="{CARD}" stroke="{ACCENT}" stroke-width="1.2"/>\n'
    body += f'    <text x="532" y="146" fill="{INK}" font-size="16" font-weight="700">{esc("kboot-workflow（持久化工作流与 Saga）" if zh else "kboot-workflow (Durable Workflow & Saga)")}</text>\n'
    body += box(532, 162, 412, 74, "Exclusive Lease + Memoized Steps" if not zh else "独占执行租约 + 确定性步骤记忆化",
                ("wf_acquire_lease guards replay against races", "wf_step(key) caches JSON result on first success") if not zh else ("wf_acquire_lease 防止并发重放竞态", "wf_step(key) 首次成功后落盘记忆，重放零重复执行"))
    body += arrow_v(738, 236, 260, ACCENT)
    body += box(532, 260, 412, 84, "Atomic Signal Wait / Deliver" if not zh else "BEGIN IMMEDIATE 原子信号等待/投递",
                ("Pre-delivered signal consumed immediately", "Missing signal parks atomically in waiting_signal", "Zero lost wakeups across restarts or races") if not zh else ("先到达信号直接消费，无需挂起", "未到达信号在事务内原子挂起 waiting_signal", "跨进程重启与并发投递严格零丢失唤醒"), stroke=ACCENT)
    body += arrow_v(738, 344, 368, ACCENT)
    body += box(532, 368, 412, 84, "Durable Sleep & Saga Safety" if not zh else "持久化休眠与 Saga 补偿不变量",
                ("wf_sleep persists wake_at_ms -> wf_wake_due_sleepers", "wf_mark_compensated preserved across step saves", "Compensated workflow cannot complete (409)") if not zh else ("wf_sleep 落盘唤醒时间 -> wf_wake_due_sleepers", "wf_mark_compensated 标记受保护不可被覆盖", "已补偿 Saga 禁止误标记完成（终态不可变 409）"))
    body += box(532, 468, 412, 74, "Compile-Time Discovery" if not zh else "编译期自动发现",
                ("namespace kboot_workflows: @WorkflowDef", "dispatch_workflow(db, ctx, workflow_id)"), fill=INK, stroke=INK, title_fill=LIGHT, sub_fill="#D4CDC0")

    foot = "全部状态机均无外部 Broker 依赖 —— 单 SQLite WAL / PostgreSQL 即可支撑企业级队列与长流程" if zh else "Zero external broker required — SQLite WAL or PostgreSQL powers durable queues & multi-day Sagas"
    body += footer_banner(582, foot)
    return svg_wrap(1000, 640, t, sub, body)


def diagram_mesh(zh):
    t = "KBOOT · 5 进程 KPM 微服务网格、熔断器与开发集群" if zh else "KBOOT · 5-PROCESS KPM MICROSERVICES MESH & DEV CLUSTER"
    sub = "kboot dev 一键编排 kboot.dev.kcl · 服务注册发现 · Round-Robin 故障转移 · 熔断恢复" if zh else "kboot dev orchestrates kboot.dev.kcl · ServiceRegistry · CircuitBreaker · live failover"
    body = header(t, sub)

    body += box(36, 114, 928, 66,
                "kboot dev --dir tests/kpm_cluster --proxy 19290 --proxy-service ledger" if not zh else "kboot dev --dir tests/kpm_cluster --proxy 19290 --proxy-service ledger",
                ("Built-in Round-Robin dev proxy · selective file-watch hot reload · dev:ps / dev:status / dev:logs / dev:restart / dev:stop",) if not zh else ("内置 Round-Robin 开发代理 · 源码监听增量热重载 · dev:ps / dev:status / dev:logs / dev:restart / dev:stop",),
                fill=INK, stroke=INK, title_fill=LIGHT, sub_fill="#D4CDC0")

    body += arrow_v(268, 180, 214)
    body += arrow_v(732, 180, 214)

    # Gateways
    body += box(36, 214, 444, 100, "2 × gateway-svc (:19200, :19201)" if not zh else "2 × gateway-svc 网关进程（:19200, :19201）",
                ("• service_discover_healthy('ledger') + Round-Robin cursor",
                 "• CircuitBreaker: Closed -> Open (503) -> HalfOpen (1 probe)",
                 "• Propagates X-Trace-Id & Idempotency-Key headers") if not zh else (
                 "• service_discover_healthy('ledger') + Round-Robin 轮询",
                 "• 熔断器：Closed -> Open (503) -> HalfOpen（严格 1 探针）",
                 "• 端到端透传 X-Trace-Id 与 Idempotency-Key"), stroke=ACCENT)

    # Control Plane / Registry
    body += box(520, 214, 444, 100, "Shared Control Plane & Coordination" if not zh else "共享协调层（ServiceRegistry / 幂等 / 锁）",
                ("• _kboot_service_instances (lease TTL heartbeat)",
                 "• _kboot_idempotency (fenced epoch, 422 hash conflict)",
                 "• _kboot_locks (monotonic fencing epoch 1..N)") if not zh else (
                 "• _kboot_service_instances（租约心跳注册表）",
                 "• _kboot_idempotency（围栏幂等键，载荷冲突 422）",
                 "• _kboot_locks（严格单调围栏纪元 1..N 分布式锁）"))

    body += arrow_v(180, 314, 356, ACCENT)
    body += arrow_v(356, 314, 356, ACCENT)
    body += arrow_v(742, 314, 356, INK, dashed=True)

    # 3 Ledgers
    for i, port in enumerate((19100, 19101, 19102)):
        x = 36 + i * 316
        killed = (i == 0)
        lbl = f"ledger-{i} (:{port})"
        lines = (
            ("Simulated kill (kpm stop)", "Traffic auto-fails over to 1 & 2") if (killed and not zh) else
            ("故障注入演示（kpm stop）", "流量自动转移至 ledger-1/2") if killed else
            ("CAS Debit · DistLock · Worker", "HMAC Webhook Inbox (exact-once)") if not zh else
            ("CAS 扣款 · 分布式锁 · 队列", "HMAC Webhook 收件箱（精确一次）")
        )
        body += box(x, 356, 296, 92, lbl, lines, stroke=ACCENT if not killed else MUTED)

    body += box(36, 474, 928, 92,
                "6 Live Multi-Process Race Storms Verified by `make test-kpm-race`" if not zh else "make test-kpm-race 实测通过全部 6 场真实多进程并发竞态风暴",
                ("1. 60x CAS Debit (0 lost updates)   2. 30x Idempotency-Key (1 debit + 422)   3. DistributedLock (0 overlap)",
                 "4. 80x Queue Enqueue (40/40 exact)  5. 30x Signed Outbox->Webhook (401/1x)  6. Live Kill Failover & CB Recovery") if not zh else (
                 "1. 60 并发 CAS 扣款（0 更新丢失）   2. 30 并发幂等风暴（1 扣款 + 422）   3. 分布式锁（0 区间重叠）",
                 "4. 80 次重复入队（40/40 精确执行）  5. 30× 签名 Webhook（401/精确 1 次） 6. 杀进程故障转移与熔断自愈"),
                stroke=INK)

    foot = "CircuitBreaker.tla + IdempotencyInbox.tla 形式化证明 + 真实 5 进程 ./kpm 集群压测双重保证" if zh else "Formally checked (CircuitBreaker.tla + IdempotencyInbox.tla) & verified live on 5 OS processes"
    body += footer_banner(588, foot)
    return svg_wrap(1000, 646, t, sub, body)


def diagram_tla_verification(zh):
    t = "KBOOT · 9 套 TLA+ / TLC 形式化验证矩阵" if zh else "KBOOT · 9-SPEC TLA+ / TLC FORMAL VERIFICATION MATRIX"
    sub = "源码精确行号锚定（anchors.sh）· 死锁检测 · 100% 动作覆盖率 · 突变体杀伤证明（Fail-Closed）" if zh else "Source-line anchored (anchors.sh) · deadlock freedom · 100% action coverage · mutant-killed invariants"
    body = header(t, sub)

    specs = [
        ("JobQueueLease.tla", "kboot-queue", "Monotonic lease_epoch & batch counts", "单调租约围栏与批次精确计数"),
        ("JobChainHandoff.tla", "kboot-queue", "Unique dedup & parent->child handoff", "幂等入队与父子任务链交接"),
        ("WorkflowSignal.tla", "kboot-workflow", "Zero lost wakeups & Saga immutability", "零丢失唤醒与 Saga 终态不可变"),
        ("OutboxRelay.tla", "kboot-orm", "UoW rollback atomicity & relay fence", "事务外箱原子性与多中继围栏"),
        ("OptimisticLock.tla", "kboot-orm", "CAS WHERE version = loaded_version", "聚合根 CAS 乐观并发零丢失"),
        ("DistributedLock.tla", "kboot-orm", "Mutual exclusion & monotonic epochs", "分布式互斥与僵尸持有者拦截"),
        ("CircuitBreaker.tla", "kboot-mesh", "Bounded HalfOpen probe cap & reset", "半开探针上限与冷却期快速失败"),
        ("IdempotencyInbox.tla", "kboot-mesh", "At-most-one effect & 422 conflict", "跨进程至多一次与载荷冲突 422"),
        ("WsHubLifecycle.tla", "kboot-realtime", "conn_gen fencing & safe close cleanup", "连接代际围栏与房间清理安全"),
    ]
    for i, (name, pkg, en_d, zh_d) in enumerate(specs):
        col = i % 3
        row = i // 3
        x = 36 + col * 316
        y = 118 + row * 124
        body += box(x, y, 296, 106, name, (f"[{pkg}]", zh_d if zh else en_d), stroke=ACCENT if col == 1 else BORDER, title_size=14.5)

    body += box(36, 496, 928, 76,
                "Fail-Closed Verification Pipeline: `make verify` & `make verify-large`" if not zh else "Fail-Closed 验证流水线：make verify 与 make verify-large",
                ("1. anchors.sh verifies source line hashes  ->  2. TLC 2.19 exhaustive BFS + deadlock check  ->  3. Planted mutants prove every invariant catches bugs") if not zh else (
                 "1. anchors.sh 校验源码精确行锚点  ->  2. TLC 2.19 穷举状态空间与死锁检验  ->  3. 注入突变体证明每条不变量均可检出缺陷"),
                fill=INK, stroke=INK, title_fill=LIGHT, sub_fill="#D4CDC0")

    foot = "9 套规约覆盖全部有状态分布式协议 · 修改任何并发敏感代码后运行 make verify 立即回归验证" if zh else "9 executable TLA+ specs guard every stateful concurrency protocol in KBoot"
    body += footer_banner(592, foot)
    return svg_wrap(1000, 650, t, sub, body)


DIAGRAMS = [
    ("kboot-layered-architecture.svg", diagram_layered),
    ("compile-time-namespaces.svg", diagram_namespaces),
    ("request-reactor-pipeline.svg", diagram_reactor),
    ("ddd-uow-outbox.svg", diagram_uow_outbox),
    ("queue-workflow-saga.svg", diagram_queue_workflow),
    ("mesh-kpm-cluster.svg", diagram_mesh),
    ("tla-verification-matrix.svg", diagram_tla_verification),
]


def main():
    os.makedirs(SVG_EN, exist_ok=True)
    os.makedirs(SVG_ZH, exist_ok=True)
    for fname, fn in DIAGRAMS:
        with open(os.path.join(SVG_EN, fname), "w", encoding="utf-8", newline="\n") as f:
            f.write(fn(False))
        with open(os.path.join(SVG_ZH, fname), "w", encoding="utf-8", newline="\n") as f:
            f.write(fn(True))
    print(f"Generated {len(DIAGRAMS)} EN + {len(DIAGRAMS)} ZH SVGs.")


if __name__ == "__main__":
    main()
