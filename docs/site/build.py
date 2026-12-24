#!/usr/bin/env python3
"""Build the fully bilingual (EN / 简体中文) KBoot documentation site in KUI style.

Matches klang's documentation site architecture and KUI visual system:
`README.md` -> `index.html`, `README.zh-CN.md` -> `README.zh-CN.html`,
`docs/**/*.md` -> `docs/**/*.html`, plus syntax-highlighted example & TLA+ source pages.

    python3 docs/site/build.py --out build/site --check
"""
import argparse
import glob
import hashlib
import html
import os
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from urllib.parse import quote, unquote

SITE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(SITE))
if SITE not in sys.path:
    sys.path.insert(0, SITE)

from code_links import build_symbol_index, enhance_html_code_and_links
from interactive_labs import replace_lab_placeholders
from kui_shell import render_actions, render_topnav_island
from landing import (
    render_guide_bot,
    render_landing,
    render_landing_footer,
    render_scrolly_walkthrough,
    render_spec_close,
    render_spec_open,
)

# Markdown pages: (source relative to repo root, output html relative to out_dir)
PAGES = [
    ("README.md", "index.html"),
    ("README.zh-CN.md", "README.zh-CN.html"),
    ("ARCHITECTURE.md", "ARCHITECTURE.html"),
    ("AGENTS.md", "AGENTS.html"),
    ("docs/index.md", "docs/index.html"),
]
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "*.md"))):
    name = os.path.basename(src)
    if name != "index.md":
        PAGES.append(("docs/" + name, "docs/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "stdlib", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/stdlib/" + name, "docs/stdlib/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "formal-verification", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/formal-verification/" + name, "docs/formal-verification/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "packages", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/packages/" + name, "docs/packages/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "tutorial", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/tutorial/" + name, "docs/tutorial/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "kboot-via-k", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/kboot-via-k/" + name, "docs/kboot-via-k/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/zh/" + name, "docs/zh/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "stdlib", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/zh/stdlib/" + name, "docs/zh/stdlib/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "formal-verification", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/zh/formal-verification/" + name, "docs/zh/formal-verification/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "packages", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/zh/packages/" + name, "docs/zh/packages/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "tutorial", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/zh/tutorial/" + name, "docs/zh/tutorial/" + name[:-3] + ".html"))
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "zh", "kboot-via-k", "*.md"))):
    name = os.path.basename(src)
    PAGES.append(("docs/zh/kboot-via-k/" + name, "docs/zh/kboot-via-k/" + name[:-3] + ".html"))
PAGES.append(("docs/site/README.md", "docs/site/index.html"))

# Highlighted source pages for core packages, example mini-projects, kpm cluster & TLA+ specs
SOURCES = []
for pat in (
    "packages/*/*.k",
    "examples/*/*.k",
    "examples/*/k.kcl",
    "examples/*/tests/*.k",
    "tests/kpm_cluster/*.k",
    "tests/kpm_cluster/*.kcl",
    "benchmarks/rust_compare/src/*.rs",
    "benchmarks/rust_compare/Cargo.toml",
    "specs/tla/*.tla",
):
    SOURCES += sorted(os.path.relpath(p, ROOT).replace(os.sep, "/") for p in glob.glob(os.path.join(ROOT, pat)))
if os.path.exists(os.path.join(ROOT, "LICENSE")):
    SOURCES.append("LICENSE")

COPIES = []
for pattern in ("svg/*.svg", "svg/zh/*.svg"):
    COPIES += sorted(os.path.relpath(p, ROOT).replace(os.sep, "/") for p in glob.glob(os.path.join(ROOT, "docs", "diagrams", pattern)))

ASSET_ARGS = []
LABS_VER = ""

# Full 1:1 EN <-> ZH document pairs across the entire site
EN_TO_ZH = {
    "index.html": "README.zh-CN.html",
    "docs/index.html": "docs/zh/index.html",
    "ARCHITECTURE.html": "docs/zh/architecture.html",
    "AGENTS.html": "docs/zh/architecture.html",
    "docs/site/index.html": "docs/zh/site.html",
}
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "*.md"))):
    stem = os.path.basename(src)[:-3]
    if stem != "index" and os.path.exists(os.path.join(ROOT, "docs", "zh", stem + ".md")):
        EN_TO_ZH[f"docs/{stem}.html"] = f"docs/zh/{stem}.html"
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "stdlib", "*.md"))):
    stem = os.path.basename(src)[:-3]
    if os.path.exists(os.path.join(ROOT, "docs", "zh", "stdlib", stem + ".md")):
        EN_TO_ZH[f"docs/stdlib/{stem}.html"] = f"docs/zh/stdlib/{stem}.html"
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "formal-verification", "*.md"))):
    stem = os.path.basename(src)[:-3]
    if os.path.exists(os.path.join(ROOT, "docs", "zh", "formal-verification", stem + ".md")):
        EN_TO_ZH[f"docs/formal-verification/{stem}.html"] = f"docs/zh/formal-verification/{stem}.html"
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "packages", "*.md"))):
    stem = os.path.basename(src)[:-3]
    if os.path.exists(os.path.join(ROOT, "docs", "zh", "packages", stem + ".md")):
        EN_TO_ZH[f"docs/packages/{stem}.html"] = f"docs/zh/packages/{stem}.html"
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "tutorial", "*.md"))):
    stem = os.path.basename(src)[:-3]
    if os.path.exists(os.path.join(ROOT, "docs", "zh", "tutorial", stem + ".md")):
        EN_TO_ZH[f"docs/tutorial/{stem}.html"] = f"docs/zh/tutorial/{stem}.html"
for src in sorted(glob.glob(os.path.join(ROOT, "docs", "kboot-via-k", "*.md"))):
    stem = os.path.basename(src)[:-3]
    if os.path.exists(os.path.join(ROOT, "docs", "zh", "kboot-via-k", stem + ".md")):
        EN_TO_ZH[f"docs/kboot-via-k/{stem}.html"] = f"docs/zh/kboot-via-k/{stem}.html"

ZH_TO_EN = {}
for k, v in EN_TO_ZH.items():
    if v not in ZH_TO_EN or k.startswith("docs/"):
        ZH_TO_EN[v] = k

TOPNAV_ITEMS = [
    ("Docs", "文档", "docs/index.html", "docs/zh/index.html",
     {"docs/index.html", "docs/zh/index.html", "docs/quickstart.html", "docs/zh/quickstart.html",
      "docs/architecture.html", "docs/zh/architecture.html", "docs/roadmap.html", "docs/zh/roadmap.html",
      "docs/diagrams.html", "docs/zh/diagrams.html", "docs/interactive-labs.html", "docs/zh/interactive-labs.html",
      "docs/verification.html", "docs/zh/verification.html",
      "docs/benchmarks.html", "docs/zh/benchmarks.html",
      "ARCHITECTURE.html", "AGENTS.html", "docs/site/index.html", "docs/zh/site.html"},
     ("docs/stdlib/", "docs/zh/stdlib/", "docs/formal-verification/", "docs/zh/formal-verification/",
      "docs/packages/", "docs/zh/packages/", "examples/", "tests/", "specs/")),
    ("Tutorial", "教程", "docs/tutorial.html", "docs/zh/tutorial.html",
     {"docs/tutorial.html", "docs/zh/tutorial.html", "docs/examples.html", "docs/zh/examples.html"},
     ("docs/tutorial/", "docs/zh/tutorial/")),
    ("KBoot via K", "KBoot via K", "docs/kboot-via-k/index.html", "docs/zh/kboot-via-k/index.html",
     set(),
     ("docs/kboot-via-k/", "docs/zh/kboot-via-k/")),
]


def is_zh_page(out_url):
    return out_url == "README.zh-CN.html" or out_url.startswith("docs/zh/")


def title_of(md_text, fallback):
    for line in md_text.split("\n"):
        m = re.match(r"^#\s+(.*)", line)
        if m:
            return re.sub(r"`", "", m.group(1)).strip()
    return fallback


def url_quote_rel(rel_path):
    return "/".join(quote(seg, safe="-._~()") for seg in rel_path.split("/"))


def label_pair(en_url, page_titles):
    zh_url = EN_TO_ZH.get(en_url)
    custom = {
        "index.html": ("Overview", "项目概览"),
        "docs/index.html": ("Documentation Hub", "文档总览"),
        "docs/architecture.html": ("Architecture & DDD", "架构设计与 DDD 分层"),
        "docs/roadmap.html": ("Kense OS Roadmap", "Kense OS 演进路线图"),
        "docs/diagrams.html": ("Architecture Diagrams", "7 张架构图解"),
        "docs/interactive-labs.html": ("Interactive Internals Lab", "交互式原理实验室 (6)"),
        "docs/quickstart.html": ("10-Min Quick Start", "10 分钟快速上手"),
        "docs/stdlib/core-strings-collections.html": ("Core, Strings & Collections", "核心、字符串与集合"),
        "docs/stdlib/os-time-json-encoding.html": ("OS, Time, JSON & Encoding", "OS、时间、JSON 与编解码"),
        "docs/stdlib/async-net-crypto-ffi.html": ("Async, Net, Crypto & FFI", "异步、网络、密码学与 FFI"),
        "docs/formal-verification/safety-ladder-contracts.html": ("01 · Safety Ladder & Contracts", "01 · 安全阶梯与契约语法"),
        "docs/formal-verification/loops-recursion-and-advanced.html": ("02 · Loops, Recursion & Prover", "02 · 循环、递归与高级证明"),
        "docs/formal-verification/k-verify-gate-and-ci.html": ("03 · 3-Phase Gate & CI Audit", "03 · 三阶段门禁与 CI 审计"),
        "docs/formal-verification/kboot-formal-architecture.html": ("04 · KBoot Kernels & TLA+", "04 · KBoot 内核与 TLA+ 双轨"),
        "docs/kboot-via-k/index.html": ("Preface · 21-Ch Map", "序言 · 硬件阶梯与目录"),
        "docs/kboot-via-k/ch00-k-compiler-architecture.html": ("00 · K Compiler Design", "00 · K 编译器架构设计"),
        "docs/kboot-via-k/ch01-aot-binary-icache-execution.html": ("01 · AOT 237KB & iCache", "01 · AOT 237KB 与 iCache"),
        "docs/kboot-via-k/ch02-memory-hierarchy-cache-lines.html": ("02 · 64B Cache & False Sharing", "02 · 64B 缓存行与伪共享"),
        "docs/kboot-via-k/ch03-atomics-memory-ordering-slabs.html": ("03 · TSO/ARM64 & Slabs", "03 · TSO/ARM64 与原子 Slab"),
        "docs/kboot-via-k/ch04-comptime-metaprogramming-aop-di.html": ("04 · const for, AOP & DI", "04 · 编译期 AOP 与 DI"),
        "docs/kboot-via-k/ch05-coroutines-task-scope-unwind.html": ("05 · Coroutines & using", "05 · 无栈协程与取消展开"),
        "docs/kboot-via-k/ch06-kqueue-epoll-keepalive-pipelining.html": ("06 · kqueue/epoll & 1M RPS", "06 · Reactor 与百万 RPS"),
        "docs/kboot-via-k/ch07-prefix8-routing-and-guards.html": ("07 · Prefix8 & Guard Chain", "07 · Prefix8 路由与守卫"),
        "docs/kboot-via-k/ch08-streaming-gzip-and-problem-detail.html": ("08 · SSE, Gzip & RFC 9457", "08 · SSE、Gzip 与 9457"),
        "docs/kboot-via-k/ch09-branchless-lut-validation-and-codec.html": ("09 · Branchless 128B LUT", "09 · 无分支 128B LUT 校验"),
        "docs/kboot-via-k/ch10-constant-time-sha256-hmac-argon2id.html": ("10 · SHA-256 & Argon2id", "10 · 单行 SHA-256 与 Argon2id"),
        "docs/kboot-via-k/ch11-hardened-jwt-totp-jwks-tls13.html": ("11 · JWT, TOTP & TLS 1.3", "11 · JWT、TOTP 与 TLS 1.3"),
        "docs/kboot-via-k/ch12-ddd-cqrs-cas-outbox.html": ("12 · 4-Layer DDD & Outbox", "12 · 四层 DDD、CAS 与外箱"),
        "docs/kboot-via-k/ch13-sqlite-wal-nvme-and-lru-cache.html": ("13 · NVMe WAL & 64-LRU", "13 · NVMe WAL 与 64 槽 LRU"),
        "docs/kboot-via-k/ch14-postgres-v3-wire-tls-and-rls.html": ("14 · PG v3 1-RTT & RLS", "14 · PG v3 单 RTT 与 RLS"),
        "docs/kboot-via-k/ch15-locks-quotas-and-layered-cache.html": ("15 · Locks, Quotas & Cache", "15 · 分布锁、配额与 L1+L2"),
        "docs/kboot-via-k/ch16-queues-zombie-fencing-worker-pools.html": ("16 · Queues & 48B Pool", "16 · ACID 队列与 48B 池"),
        "docs/kboot-via-k/ch17-durable-workflows-signals-sagas.html": ("17 · Workflows & Sagas", "17 · 工作流、信号与 Saga"),
        "docs/kboot-via-k/ch18-mesh-breakers-bulkheads-realtime.html": ("18 · Breakers, 64B & WsHub", "18 · 熔断、64B 桶与 WsHub"),
        "docs/kboot-via-k/ch19-tla-methodology-and-counterexamples.html": ("19 · 34 TLA+ & Forensics", "19 · 34 套 TLA+ 与反例取证"),
        "docs/kboot-via-k/ch20-race-storms-observability-runbook.html": ("20 · Race, 203M Metrics & Ops", "20 · 竞态、203M 监控与排障"),
        "docs/tutorial.html": ("Textbook Syllabus (9 Ch)", "实战教材大纲（9 章）"),
        "docs/tutorial/ch01-mental-model.html": ("Ch 1 · Mental Model & 5 Namespaces", "第 1 章 · 心智模型与 5 命名空间"),
        "docs/tutorial/ch02-http-validation.html": ("Ch 2 · HTTP Routes, Auth & Validation", "第 2 章 · 路由、鉴权与校验"),
        "docs/tutorial/ch03-ddd-modeling.html": ("Ch 3 · DDD Aggregates, Money & Errors", "第 3 章 · DDD 聚合、Money 与错误"),
        "docs/tutorial/ch04-orm-transactions.html": ("Ch 4 · ORM, Migrations, CAS & Outbox", "第 4 章 · ORM、迁移、CAS 与外箱"),
        "docs/tutorial/ch05-config-observability.html": ("Ch 5 · Config, Logs & Prometheus", "第 5 章 · 配置、脱敏日志与监控"),
        "docs/tutorial/ch06-realtime-inertia.html": ("Ch 6 · WebSocket, Presence & Inertia v2", "第 6 章 · 实时协同与 Inertia v2"),
        "docs/tutorial/ch07-queues-cron.html": ("Ch 7 · Durable Queues, Chains & Cron", "第 7 章 · 持久化队列、任务链与 Cron"),
        "docs/tutorial/ch08-workflows-saga.html": ("Ch 8 · Memoized Workflows & Sagas", "第 8 章 · 记忆化工作流与 Saga"),
        "docs/tutorial/ch09-mesh-cluster.html": ("Ch 9 · Mesh, Breakers & kboot dev", "第 9 章 · 微服务网格与 5 进程集群"),
        "docs/examples.html": ("5 Runnable Mini-Projects", "5 个可运行实战项目"),
        "docs/verification.html": ("TLA+ & Race Proofs", "TLA+ 形式化验证与压测"),
        "docs/benchmarks.html": ("Pure-K Benchmarks", "16 项纯 K 性能基准"),
        "docs/site/index.html": ("Site Generator", "文档站生成器"),
        "docs/packages/kboot.html": ("Prelude & 5 Namespaces", "总装配与 5 大命名空间"),
        "docs/packages/kboot-lifecycle.html": ("Lifecycle, Reactor & Ticks", "生命周期、探针与停机"),
        "docs/packages/kboot-production.html": ("Production & Scaling", "生产部署、多线程与排障"),
        "docs/packages/kboot-config.html": ("Config & .env Loading", "配置加载与必填校验"),
        "docs/packages/kboot-config-observability.html": ("Redacted Logs & Tracing", "密钥脱敏与结构化日志"),
        "docs/packages/kboot-config-metrics.html": ("Prometheus Metrics", "Prometheus 指标与告警"),
        "docs/packages/kboot-ddd.html": ("Decorators & Aggregates", "装饰器、限界上下文与聚合"),
        "docs/packages/kboot-ddd-values.html": ("EntityId, Money & Trace", "EntityId、Money 与追踪 ID"),
        "docs/packages/kboot-ddd-errors-uow.html": ("DomainError, UoW & Events", "错误映射、UoW 与事件"),
        "docs/packages/kboot-orm.html": ("Pool, 64-Slot LRU & @Table", "连接池、LRU 与 @Table"),
        "docs/packages/kboot-orm-crud.html": ("CRUD, Migrations & Backup", "CRUD、迁移校验与热备"),
        "docs/packages/kboot-orm-transactions.html": ("Transactions, CAS & Outbox", "事务、CAS 与事务外箱"),
        "docs/packages/kboot-orm-cache-lock.html": ("TTL Cache & Fenced Locks", "TTL 缓存与租约分布锁"),
        "docs/packages/kboot-http.html": ("Routing & Decorators", "14 装饰器与 Prefix8 路由"),
        "docs/packages/kboot-http-reactor.html": ("512-Peer Keep-Alive Reactor", "512 并发 Keep-Alive Reactor"),
        "docs/packages/kboot-http-middleware.html": ("@Throttle, CORS & OpenAPI", "限流、CORS 与 OpenAPI 3.1"),
        "docs/packages/kboot-auth.html": ("Pure-K SHA-256 & PBKDF2", "纯 K 密码学与常量时间"),
        "docs/packages/kboot-auth-jwt-rbac.html": ("JWT Rotation & Guards", "JWT 零停机轮换与守卫"),
        "docs/packages/kboot-auth-apikey-pkce.html": ("API Keys, PKCE & RBAC", "哈希 API Key、PKCE 与 RBAC"),
        "docs/packages/kboot-validation.html": ("13 Decorators & ValidationBag", "13 装饰器与 422 校验"),
        "docs/packages/kboot-validation-patch-json.html": ("Patch<T> & Zero-Macro JSON", "三态 Patch<T> 与 JSON"),
        "docs/packages/kboot-validation-security.html": ("@Sensitive & SSRF Defense", "敏感脱敏与 @PublicUrl 防 SSRF"),
        "docs/packages/kboot-realtime.html": ("RFC 6455 WS & Handshake", "WebSocket 握手与帧协议"),
        "docs/packages/kboot-realtime-hub.html": ("WsHub, Presence & WakeHub", "WsHub、在线状态与唤醒"),
        "docs/packages/kboot-realtime-sse-redis.html": ("Safe SSE & Redis RESP", "防注入 SSE 与纯 K Redis"),
        "docs/packages/kboot-inertia.html": ("Inertia v2 Protocol & API", "Inertia v2 协议与首屏水合"),
        "docs/packages/kboot-inertia-partial.html": ("Partial Reload Optimization", "局部 Props 重载与性能"),
        "docs/packages/kboot-inertia-forms.html": ("Form Errors & Safe Redirects", "表单回显与防开放重定向"),
        "docs/packages/kboot-queue.html": ("@Job, Unique & Lease Fence", "@Job、唯一入队与租约围栏"),
        "docs/packages/kboot-queue-chains-cron.html": ("Chains & Batch Progress", "父子任务链与批处理"),
        "docs/packages/kboot-queue-dlq-cron.html": ("Backoff, DLQ & @Scheduled", "退避重试、死信与 Cron"),
        "docs/packages/kboot-workflow.html": ("@WorkflowDef & wf_step", "@WorkflowDef 与记忆化步骤"),
        "docs/packages/kboot-workflow-signals-saga.html": ("Atomic Signals & Sleep", "零丢唤醒信号与定时休眠"),
        "docs/packages/kboot-workflow-compensation.html": ("Saga Compensation & Recovery", "逆序 Saga 补偿与崩溃恢复"),
        "docs/packages/kboot-mesh.html": ("Discovery & Round-Robin", "服务发现与 Round-Robin"),
        "docs/packages/kboot-mesh-breaker.html": ("CircuitBreaker & Fencing", "三态熔断器与半开围栏"),
        "docs/packages/kboot-mesh-idempotency.html": ("Idempotency-Key & Inbox", "幂等键围栏与事件收件箱"),
        "docs/packages/kboot-cli.html": ("doctor & new Scaffolding", "doctor 诊断与 new 脚手架"),
        "docs/packages/kboot-cli-generators.html": ("7 make:* DDD Generators", "7 个 make:* 代码生成器"),
        "docs/packages/kboot-cli-dev.html": ("kboot.dev.kcl & Hot Reload", "kboot.dev.kcl 与多进程热重载"),
    }
    if en_url in custom:
        return custom[en_url][0], custom[en_url][1], False
    en_t = page_titles.get(en_url, os.path.basename(en_url))
    zh_t = page_titles.get(zh_url, en_t) if zh_url else en_t
    return en_t, zh_t, (zh_url is None)


def build_sidebar_groups():
    page_titles = {}
    built_urls = set()
    for src_rel, out_url in PAGES:
        src_path = os.path.join(ROOT, src_rel)
        if os.path.exists(src_path):
            text = open(src_path, encoding="utf-8").read()
            page_titles[out_url] = title_of(text, os.path.basename(src_rel))
            built_urls.add(out_url)

    overview_order = [
        "index.html",
        "docs/index.html",
        "docs/quickstart.html",
        "docs/interactive-labs.html",
        "docs/architecture.html",
        "docs/roadmap.html",
        "docs/diagrams.html",
        "docs/site/index.html",
    ]
    stdlib_order = [
        "docs/stdlib/core-strings-collections.html",
        "docs/stdlib/os-time-json-encoding.html",
        "docs/stdlib/async-net-crypto-ffi.html",
    ]
    formal_order = [
        "docs/formal-verification/safety-ladder-contracts.html",
        "docs/formal-verification/loops-recursion-and-advanced.html",
        "docs/formal-verification/k-verify-gate-and-ci.html",
        "docs/formal-verification/kboot-formal-architecture.html",
    ]
    kvk_groups = [
        ("kvk-p1", "KBoot via K · I. Compiler & HW", "KBoot via K · 一 编译器与硬件", [
            "docs/kboot-via-k/index.html",
            "docs/kboot-via-k/ch00-k-compiler-architecture.html",
            "docs/kboot-via-k/ch01-aot-binary-icache-execution.html",
            "docs/kboot-via-k/ch02-memory-hierarchy-cache-lines.html",
            "docs/kboot-via-k/ch03-atomics-memory-ordering-slabs.html",
            "docs/kboot-via-k/ch04-comptime-metaprogramming-aop-di.html",
        ], False),
        ("kvk-p2", "KBoot via K · II. Reactor", "KBoot via K · 二 协程与网络", [
            "docs/kboot-via-k/ch05-coroutines-task-scope-unwind.html",
            "docs/kboot-via-k/ch06-kqueue-epoll-keepalive-pipelining.html",
            "docs/kboot-via-k/ch07-prefix8-routing-and-guards.html",
            "docs/kboot-via-k/ch08-streaming-gzip-and-problem-detail.html",
        ], False),
        ("kvk-p3", "KBoot via K · III. Crypto", "KBoot via K · 三 校验与安全", [
            "docs/kboot-via-k/ch09-branchless-lut-validation-and-codec.html",
            "docs/kboot-via-k/ch10-constant-time-sha256-hmac-argon2id.html",
            "docs/kboot-via-k/ch11-hardened-jwt-totp-jwks-tls13.html",
        ], False),
        ("kvk-p4", "KBoot via K · IV. Storage", "KBoot via K · 四 DDD 与存储", [
            "docs/kboot-via-k/ch12-ddd-cqrs-cas-outbox.html",
            "docs/kboot-via-k/ch13-sqlite-wal-nvme-and-lru-cache.html",
            "docs/kboot-via-k/ch14-postgres-v3-wire-tls-and-rls.html",
            "docs/kboot-via-k/ch15-locks-quotas-and-layered-cache.html",
        ], False),
        ("kvk-p5", "KBoot via K · V. Mesh & TLA+", "KBoot via K · 五 网格与 TLA+", [
            "docs/kboot-via-k/ch16-queues-zombie-fencing-worker-pools.html",
            "docs/kboot-via-k/ch17-durable-workflows-signals-sagas.html",
            "docs/kboot-via-k/ch18-mesh-breakers-bulkheads-realtime.html",
            "docs/kboot-via-k/ch19-tla-methodology-and-counterexamples.html",
            "docs/kboot-via-k/ch20-race-storms-observability-runbook.html",
        ], False),
    ]
    textbook_order = [
        "docs/tutorial.html",
        "docs/tutorial/ch01-mental-model.html",
        "docs/tutorial/ch02-http-validation.html",
        "docs/tutorial/ch03-ddd-modeling.html",
        "docs/tutorial/ch04-orm-transactions.html",
        "docs/tutorial/ch05-config-observability.html",
        "docs/tutorial/ch06-realtime-inertia.html",
        "docs/tutorial/ch07-queues-cron.html",
        "docs/tutorial/ch08-workflows-saga.html",
        "docs/tutorial/ch09-mesh-cluster.html",
        "docs/examples.html",
    ]
    module_groups = [
        ("mod-kboot", "kboot · Core & Prelude", "kboot · 总装配与生命周期", [
            "docs/packages/kboot.html",
            "docs/packages/kboot-lifecycle.html",
            "docs/packages/kboot-production.html",
        ], False),
        ("mod-config", "kboot-config · Config & Logs", "kboot-config · 配置与可观测", [
            "docs/packages/kboot-config.html",
            "docs/packages/kboot-config-observability.html",
            "docs/packages/kboot-config-metrics.html",
        ], False),
        ("mod-ddd", "kboot-ddd · Domain Kernel", "kboot-ddd · DDD 领域内核", [
            "docs/packages/kboot-ddd.html",
            "docs/packages/kboot-ddd-values.html",
            "docs/packages/kboot-ddd-errors-uow.html",
        ], False),
        ("mod-orm", "kboot-orm · Persistence", "kboot-orm · 持久化引擎", [
            "docs/packages/kboot-orm.html",
            "docs/packages/kboot-orm-crud.html",
            "docs/packages/kboot-orm-transactions.html",
            "docs/packages/kboot-orm-cache-lock.html",
        ], False),
        ("mod-http", "kboot-http · Web & Reactor", "kboot-http · Web 与路由", [
            "docs/packages/kboot-http.html",
            "docs/packages/kboot-http-reactor.html",
            "docs/packages/kboot-http-middleware.html",
        ], False),
        ("mod-auth", "kboot-auth · Crypto & Auth", "kboot-auth · 密码学与鉴权", [
            "docs/packages/kboot-auth.html",
            "docs/packages/kboot-auth-jwt-rbac.html",
            "docs/packages/kboot-auth-apikey-pkce.html",
        ], False),
        ("mod-validation", "kboot-validation · DTO & Patch", "kboot-validation · 校验与编解码", [
            "docs/packages/kboot-validation.html",
            "docs/packages/kboot-validation-patch-json.html",
            "docs/packages/kboot-validation-security.html",
        ], False),
        ("mod-realtime", "kboot-realtime · WS & SSE", "kboot-realtime · 实时通信", [
            "docs/packages/kboot-realtime.html",
            "docs/packages/kboot-realtime-hub.html",
            "docs/packages/kboot-realtime-sse-redis.html",
        ], False),
        ("mod-inertia", "kboot-inertia · SPA Protocol", "kboot-inertia · 全栈 SPA", [
            "docs/packages/kboot-inertia.html",
            "docs/packages/kboot-inertia-partial.html",
            "docs/packages/kboot-inertia-forms.html",
        ], False),
        ("mod-queue", "kboot-queue · Queue & Cron", "kboot-queue · 持久化队列", [
            "docs/packages/kboot-queue.html",
            "docs/packages/kboot-queue-chains-cron.html",
            "docs/packages/kboot-queue-dlq-cron.html",
        ], False),
        ("mod-workflow", "kboot-workflow · Saga Engine", "kboot-workflow · 工作流与 Saga", [
            "docs/packages/kboot-workflow.html",
            "docs/packages/kboot-workflow-signals-saga.html",
            "docs/packages/kboot-workflow-compensation.html",
        ], False),
        ("mod-mesh", "kboot-mesh · Service Mesh", "kboot-mesh · 微服务网格", [
            "docs/packages/kboot-mesh.html",
            "docs/packages/kboot-mesh-breaker.html",
            "docs/packages/kboot-mesh-idempotency.html",
        ], False),
        ("mod-cli", "kboot-cli · CLI & Dev Cluster", "kboot-cli · 脚手架与编排", [
            "docs/packages/kboot-cli.html",
            "docs/packages/kboot-cli-generators.html",
            "docs/packages/kboot-cli-dev.html",
        ], False),
    ]
    quality_order = [
        "docs/verification.html",
        "docs/benchmarks.html",
    ]

    groups = []

    def add_group(key, en_label, zh_label, urls, default_open=True):
        items = []
        for en_u in urls:
            if en_u not in built_urls:
                continue
            zh_u = EN_TO_ZH.get(en_u, en_u)
            en_t, zh_t, en_only = label_pair(en_u, page_titles)
            items.append((url_quote_rel(en_u), url_quote_rel(zh_u), en_t, zh_t, en_only))
        if items:
            groups.append((key, en_label, zh_label, items, default_open))

    add_group("overview", "Overview & Getting Started", "概览与快速上手", overview_order, True)
    add_group("stdlib", "K Standard Library", "K 标准库参考", stdlib_order, True)
    add_group("textbook", "Textbook & Mini-Projects", "教材与实战项目", textbook_order, True)
    add_group("formal-verify", "Native Formal Verification", "原生数学形式化验证", formal_order, True)
    for gkey, gen, gzh, gurls, gopen in module_groups:
        add_group(gkey, gen, gzh, gurls, gopen)
    add_group("quality", "TLA+ Proofs & Benchmarks", "TLA+ 并发验证与基准", quality_order, False)
    for gkey, gen, gzh, gurls, gopen in kvk_groups:
        add_group(gkey, gen, gzh, gurls, gopen)

    # Highlighted source files (framework packages + examples + TLA+)
    pkg_sources = [s for s in SOURCES if s.startswith("packages/")]
    if pkg_sources:
        items = [(s + ".html", s + ".html", os.path.basename(s), os.path.basename(s), False) for s in pkg_sources]
        groups.append(("pkg-src", "Framework Sources", "框架核心源码", items, False))

    ex_sources = [s for s in SOURCES if s.startswith("examples/") or s.startswith("tests/")]
    if ex_sources:
        items = [(s + ".html", s + ".html", s, s, False) for s in ex_sources]
        groups.append(("example-src", "Example Sources", "示例项目源码", items, False))

    tla_sources = [s for s in SOURCES if s.startswith("specs/tla/")]
    if tla_sources:
        items = [(s + ".html", s + ".html", os.path.basename(s), os.path.basename(s), False) for s in tla_sources]
        groups.append(("tla-src", "TLA+ Specifications", "TLA+ 规约源码", items, False))

    return groups


def render_topnav(root, out_url):
    return render_topnav_island(root, out_url, is_zh_page(out_url), TOPNAV_ITEMS)


def render_sidebar(root, out_url, groups):
    zh_mode = is_zh_page(out_url)
    quoted_out = url_quote_rel(out_url)
    quoted_equiv = url_quote_rel(ZH_TO_EN.get(out_url, out_url))
    parts = []
    chevron = '<svg class="sb-group-chevron" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M6 4l4 4-4 4"/></svg>'
    for key, en_g, zh_g, items, default_open in groups:
        contains_active = any(en_u == quoted_out or zh_u == quoted_out for en_u, zh_u, _, _, _ in items)
        open_attr = " open" if (default_open or contains_active) else ""
        rows = []
        for en_u, zh_u, en_t, zh_t, en_only in items:
            target_u = zh_u if zh_mode else en_u
            is_active = (quoted_out == target_u) or (zh_mode and target_u == en_u and quoted_equiv == en_u)
            cur = ' aria-current="page"' if is_active else ""
            href = zh_u if zh_mode else en_u
            txt = zh_t if zh_mode else en_t
            badge = '<span class="sb-en-badge">EN</span>' if en_only else ""
            rows.append(
                f'<a class="sb-row" href="{root}{href}" title="{html.escape(txt)}" '
                f'data-en-href="{root}{en_u}" data-zh-href="{root}{zh_u}"{cur}>'
                f'<span class="sb-row-label" data-en="{html.escape(en_t)}" data-zh="{html.escape(zh_t)}">{html.escape(txt)}</span>'
                f'{badge}</a>'
            )
        g_txt = zh_g if zh_mode else en_g
        parts.append(
            f'<details class="sb-group" data-group="{key}"{open_attr}>'
            f'<summary class="sb-group-head" title="{html.escape(g_txt)}">'
            f'<span class="sb-group-label">{chevron}<span data-en="{html.escape(en_g)}" data-zh="{html.escape(zh_g)}">{html.escape(g_txt)}</span></span>'
            f'<span class="sb-group-count">{len(items)}</span>'
            f'</summary>'
            f'<div class="sb-rows">{"".join(rows)}</div>'
            f'</details>'
        )
    return "".join(parts)


def render_lang_dropdown(root, out_url):
    zh_mode = is_zh_page(out_url)
    has_pair = (out_url in EN_TO_ZH) or (out_url in ZH_TO_EN)
    en_href = root + url_quote_rel(ZH_TO_EN[out_url]) if out_url in ZH_TO_EN else (root + url_quote_rel(out_url) if not zh_mode else root + "index.html")
    zh_href = root + url_quote_rel(EN_TO_ZH[out_url]) if out_url in EN_TO_ZH else (root + url_quote_rel(out_url) if zh_mode else root + "README.zh-CN.html")
    return render_actions(root, out_url, zh_mode, has_pair, en_href, zh_href)


def render_doc_head(root, out_url, src_rel, groups):
    zh_mode = is_zh_page(out_url)
    quoted_out = url_quote_rel(out_url)
    quoted_equiv = url_quote_rel(ZH_TO_EN.get(out_url, out_url))
    en_group, zh_group = "Docs", "文档"
    for _, eg, zg, items, _ in groups:
        if any(eu == quoted_equiv or zu == quoted_out for eu, zu, _, _, _ in items):
            en_group, zh_group = eg, zg
            break
    pill = f'<span class="doc-source-pill">{html.escape(src_rel)}</span>' if src_rel else ""
    return (
        f'<div class="doc-crumb">'
        f'<span data-en="{html.escape(en_group)}" data-zh="{html.escape(zh_group)}">{html.escape(zh_group if zh_mode else en_group)}</span>'
        f'<span>/</span>{pill}</div>'
    )


def render_pager(root, out_url, groups):
    zh_mode = is_zh_page(out_url)
    quoted_out = url_quote_rel(out_url)
    order = []
    seen = set()
    for key, _, _, items, _ in groups:
        if key in ("pkg-src", "example-src", "tla-src"):
            continue
        for en_u, zh_u, en_t, zh_t, _ in items:
            u = zh_u if zh_mode else en_u
            if u not in seen and "#" not in u:
                seen.add(u)
                order.append((u, en_t, zh_t))

    idx = next((i for i, (u, _, _) in enumerate(order) if u == quoted_out), None)
    if idx is None:
        return ""

    prev_html = ""
    next_html = ""
    if idx > 0:
        pu, pen, pzh = order[idx - 1]
        pdir = "← 上一页" if zh_mode else "← Previous"
        ptxt = pzh if zh_mode else pen
        prev_html = (
            f'<a class="pager-link prev" href="{root}{pu}">'
            f'<span class="pager-dir" data-en="← Previous" data-zh="← 上一页">{pdir}</span>'
            f'<span class="pager-title" data-en="{html.escape(pen)}" data-zh="{html.escape(pzh)}">{html.escape(ptxt)}</span></a>'
        )
    if idx + 1 < len(order):
        nu, nen, nzh = order[idx + 1]
        ndir = "下一页 →" if zh_mode else "Next →"
        ntxt = nzh if zh_mode else nen
        next_html = (
            f'<a class="pager-link next" href="{root}{nu}">'
            f'<span class="pager-dir" data-en="Next →" data-zh="下一页 →">{ndir}</span>'
            f'<span class="pager-title" data-en="{html.escape(nen)}" data-zh="{html.escape(nzh)}">{html.escape(ntxt)}</span></a>'
        )
    if not prev_html and not next_html:
        return ""
    return f'<nav class="doc-pager" aria-label="Pagination">{prev_html}{next_html}</nav>'


def generate_dark_svgs(out_dir):
    """Emit crisp native dark-mode SVGs under svg/dark/ and svg/zh/dark/."""
    ET.register_namespace("", "http://www.w3.org/2000/svg")
    for sub in ("svg", "svg/zh"):
        src_dir = os.path.join(ROOT, "docs", "diagrams", sub)
        dst_dir = os.path.join(out_dir, "docs", "diagrams", sub, "dark")
        if not os.path.isdir(src_dir):
            continue
        os.makedirs(dst_dir, exist_ok=True)
        for src_path in sorted(glob.glob(os.path.join(src_dir, "*.svg"))):
            tree = ET.parse(src_path)
            root_el = tree.getroot()
            for el in root_el.iter():
                tag = el.tag.split("}")[-1]
                fill = el.attrib.get("fill")
                stroke = el.attrib.get("stroke")
                f_up = fill.upper() if fill else None
                s_up = stroke.upper() if stroke else None

                if tag == "rect":
                    if f_up == "#F8F6F0":
                        el.set("fill", "#0c0d11")
                    elif f_up == "#FDFCF9":
                        el.set("fill", "#151821")
                        if s_up == "#D4CDC0":
                            el.set("stroke", "#2b303f")
                        elif s_up == "#141413":
                            el.set("stroke", "#4f566d")
                        elif s_up == "#394DF2":
                            el.set("stroke", "#6e80ff")
                        elif s_up == "#645F56":
                            el.set("stroke", "#52586c")
                    elif f_up in ("#141413", "#232321"):
                        el.set("fill", "#242a3d")
                        if s_up == "#141413":
                            el.set("stroke", "#7888ff")
                    elif f_up == "#394DF2":
                        el.set("fill", "#4356f6")
                elif tag in ("path", "polyline"):
                    if s_up == "#141413":
                        el.set("stroke", "#d6d9e2")
                    elif s_up == "#394DF2":
                        el.set("stroke", "#8292ff")
                    elif s_up == "#645F56":
                        el.set("stroke", "#8e95a8")
                elif tag == "text":
                    if f_up == "#141413":
                        el.set("fill", "#f4f5f8")
                    elif f_up == "#FDFCF9":
                        el.set("fill", "#ffffff")
                    elif f_up == "#645F56":
                        el.set("fill", "#9ea5b8")
                    elif f_up == "#D4CDC0":
                        el.set("fill", "#c7ccd9")
                    elif f_up == "#394DF2":
                        el.set("fill", "#8c9bff")

            tree.write(os.path.join(dst_dir, os.path.basename(src_path)), encoding="utf-8", xml_declaration=True)


_TBL_NUM_RE = re.compile(
    r"^[~≈<>≤≥±+\-–—]?\s*(?:0x[0-9a-fA-F]+|v?\d[\d,_.]*(?:\s*[-–—/×x]\s*\d[\d,_.]*)?)"
    r"(?:\s*(?:%|ms|µs|us|ns|s|min|h|d|B|KB|KiB|MB|MiB|GB|GiB|TB|bps|KB/s|MB/s|GB/s|ops/s|req/s|RPS|QPS|Hz|MHz|GHz|×|x|pt|px|rem|条|个|项|次|行|核|包|套|章|卷|层|级|年|天|小时|分钟|秒))?$"
)
_TBL_NEUTRAL_RE = re.compile(r"^[-–—/·•\s]*$|^(?:N/A|n/a|TBD|None|无)$")
_TBL_RE = re.compile(r"(<div\s+class=\"table-wrap\">\s*)?<table\b([^>]*)>(.*?)</table>(\s*</div>)?", re.S)
_TR_RE = re.compile(r"<tr\b([^>]*)>(.*?)</tr>", re.S)
_CELL_RE = re.compile(r"<(t[hd])\b([^>]*)>(.*?)</\1>", re.S)


def _tbl_visual_len(cell_html):
    t = html.unescape(re.sub(r"<[^>]+>", "", cell_html))
    t = re.sub(r"\s+", " ", t).strip()
    n = 0.0
    for ch in t:
        n += 1.85 if (ord(ch) > 127 and ch not in "·•—–×±≤≥≈→←↔✓✗⚠✅❌") else 1.0
    return n, t


def _tbl_pct_val(vals, q):
    if not vals:
        return 0.0
    s = sorted(vals)
    return s[min(len(s) - 1, int(round((len(s) - 1) * q)))]


def _add_cls_attr(attrs, cls_name):
    if not cls_name:
        return attrs
    m = re.search(r'\bclass="([^"]*)"', attrs)
    if m:
        existing = m.group(1).split()
        if cls_name in existing:
            return attrs
        return attrs[:m.start()] + f'class="{m.group(1)} {cls_name}"' + attrs[m.end():]
    return f'{attrs} class="{cls_name}"'


def optimize_tables_html(raw_html):
    """Wrap doc tables in .table-wrap with content-aware <colgroup>, min-width, and semantic col classes."""
    def repl(m):
        pre_wrap, attrs, inner, post_wrap = m.group(1), m.group(2), m.group(3), m.group(4)
        if 'class="' in attrs or "colspan" in inner or "rowspan" in inner or "<table" in inner:
            return m.group(0)
        rows_raw = _TR_RE.findall(inner)
        grid = []
        for _, r_inner in rows_raw:
            cells = _CELL_RE.findall(r_inner)
            if cells:
                grid.append(cells)
        if not grid:
            return m.group(0)
        ncols = max(len(r) for r in grid)
        if ncols < 2:
            return m.group(0)

        cols = []
        for ci in range(ncols):
            hdr_w = 0.0
            body_lens = []
            num_hits = 0
            non_neutral = 0
            for ri, row in enumerate(grid):
                if ci >= len(row):
                    continue
                tag, _, content = row[ci]
                w, txt = _tbl_visual_len(content)
                if ri == 0 and tag == "th":
                    hdr_w = w
                else:
                    body_lens.append(w)
                    if not _TBL_NEUTRAL_RE.match(txt):
                        non_neutral += 1
                        if _TBL_NUM_RE.match(txt):
                            num_hits += 1
            max_w = max(body_lens) if body_lens else 0.0
            p75_w = _tbl_pct_val(body_lens, 0.75)
            is_num = non_neutral >= 2 and (num_hits / non_neutral) >= 0.80 and hdr_w <= 22.0
            hdr_px = min(180.0, hdr_w * 8.2 + 34.0)
            if is_num:
                cls = "col-num"
                min_px = max(88.0, hdr_px, min(158.0, max_w * 7.6 + 34.0))
                grow = 0.05
            elif max_w <= 16.0 and hdr_w <= 16.0:
                cls = "col-compact" if (max_w <= 14.0 and hdr_w <= 14.0) else ""
                min_px = max(88.0, hdr_px, min(152.0, max_w * 7.6 + 34.0))
                grow = 0.08 if cls else 0.16
            elif p75_w <= 34.0:
                cls = ""
                rep = max(hdr_w, 0.75 * p75_w + 0.25 * max_w)
                min_px = max(124.0, hdr_px, min(168.0, min(rep, 26.0) * 5.8 + 26.0))
                grow = max(0.35, min(1.3, (rep / 24.0) ** 0.75))
            else:
                cls = ""
                rep = max(hdr_w, 0.80 * p75_w + 0.20 * max_w)
                min_px = max(172.0, hdr_px, min(220.0, 145.0 + min(rep, 120.0) * 0.50))
                grow = max(1.5, min(6.0, 1.0 + ((max(rep, 25.0) - 24.0) ** 0.72) * 0.24))
            cols.append((cls, min_px, grow))

        sum_min = sum(c[1] for c in cols)
        ref_w = max(800.0, sum_min)
        surplus = max(0.0, ref_w - sum_min)
        tot_grow = sum(c[2] for c in cols) or 1.0
        widths_px = [c[1] + surplus * (c[2] / tot_grow) for c in cols]
        tot_px = sum(widths_px)
        pcts = [round(w / tot_px * 100.0, 1) for w in widths_px]
        diff = round(100.0 - sum(pcts), 1)
        idx_max = max(range(ncols), key=lambda i: pcts[i])
        pcts[idx_max] = round(pcts[idx_max] + diff, 1)
        tbl_min = round(min(sum_min, 1280.0))

        colgroup = "<colgroup>" + "".join(
            f'<col style="width:{pcts[i]}%"' + (f' class="{cols[i][0]}"' if cols[i][0] else "") + ">"
            for i in range(ncols)
        ) + "</colgroup>"

        # Strip any pandoc-emitted colgroup and annotate semantic cell classes
        cleaned = re.sub(r"<colgroup\b[^>]*>.*?</colgroup>", "", inner, flags=re.S)
        col_classes = [c[0] for c in cols]
        if any(col_classes):
            def row_repl(rm):
                r_attrs, r_inner = rm.group(1), rm.group(2)
                idx = [0]
                def cell_repl(cm):
                    ci = idx[0]
                    idx[0] += 1
                    tag, c_attrs, c_body = cm.group(1), cm.group(2), cm.group(3)
                    cc = col_classes[ci] if ci < len(col_classes) else ""
                    if cc:
                        c_attrs = _add_cls_attr(c_attrs, cc)
                    return f"<{tag}{c_attrs}>{c_body}</{tag}>"
                return f"<tr{r_attrs}>{_CELL_RE.sub(cell_repl, r_inner)}</tr>"
            cleaned = _TR_RE.sub(row_repl, cleaned)

        new_table = f'<table{attrs} data-cols="{ncols}" style="--tbl-min-w:{tbl_min}px">{colgroup}{cleaned}</table>'
        if pre_wrap and post_wrap:
            return f"{pre_wrap}{new_table}{post_wrap}"
        return f'<div class="table-wrap">{new_table}</div>'

    return _TBL_RE.sub(repl, raw_html)


def apply_kui_chrome(out_path, root, out_url, src_rel, groups, sym_index=None, is_source_page=False):
    raw = open(out_path, encoding="utf-8").read()
    is_home = out_url in ("index.html", "README.zh-CN.html")
    zh_mode = is_zh_page(out_url)
    doc_footer = (
        '<footer class="doc-footer">'
        '<span data-en="KBoot Framework · Kense Labs" data-zh="KBoot 纯 K 全栈框架 · Kense Labs">'
        + ("KBoot 纯 K 全栈框架 · Kense Labs" if zh_mode else "KBoot Framework · Kense Labs")
        + "</span>"
        + (
            f'<span><span data-en="Built from" data-zh="源文件">{"源文件" if zh_mode else "Built from"}</span> '
            f'<a href="https://github.com/kense-labs/kboot/blob/main/{html.escape(src_rel)}"><code>{html.escape(src_rel)}</code></a></span>'
            if src_rel else ""
        )
        + "</footer>"
    )
    kb_href = f"{root}README.zh-CN.html" if zh_mode else f"{root}index.html"
    kb_title = "返回 KBoot 首页" if zh_mode else "KBoot home"
    brand_lockup = (
        '<div class="brand-split">'
        f'<a class="brand-home" href="{kb_href}" '
        f'data-en-href="{root}index.html" data-zh-href="{root}README.zh-CN.html" '
        f'aria-label="{kb_title}" title="{kb_title}" '
        'data-en-title="KBoot home" data-zh-title="返回 KBoot 首页">'
        '<svg class="k-brand-emblem" width="24" height="24" viewBox="0 0 100 100" fill="none" aria-hidden="true">'
        '<defs><clipPath id="kense-bars-top">'
        '<path d="M42.2 12.8H48.4L62.2 31.1L56.7 36.3L38.1 16.9L41.4 13.4Z"/>'
        '<path d="M55.3 12.8H65.1L72.9 22.8L66.5 27.9L55.3 13.5Z"/>'
        '<path d="M71.8 12.8H84.1L76.5 18.9L71.8 12.8Z"/>'
        '</clipPath></defs>'
        '<path fill="currentColor" d="M33.8 14.6V46.7L47.0 35.8L52.2 41.3L38.0 54.0H57.4L85.8 86.4H57.3L34.0 61.2V72.5L17.6 86.8H14.2V34.0Z"/>'
        '<g fill="currentColor">'
        '<path d="M42.2 12.8H48.4L62.2 31.1L56.7 36.3L38.1 16.9L41.4 13.4Z"/>'
        '<path d="M55.3 12.8H65.1L72.9 22.8L66.5 27.9L55.3 13.5Z"/>'
        '<path d="M71.8 12.8H84.1L76.5 18.9L71.8 12.8Z"/>'
        '</g>'
        '<path clip-path="url(#kense-bars-top)" fill="#4D60FD" d="M36 11H86V14.2C83.2 14.2 81.8 14.8 79.8 14.5C77.5 14.1 76.2 13.0 74.0 15.2C71.8 17.4 69.2 17.0 66.8 15.7C64.2 14.4 62.2 16.2 60.0 20.1C57.6 24.0 54.4 16.4 50.8 17.2C47.5 17.9 45.2 21.2 41.8 21.1C39.2 21.0 37.2 18.2 36 16.5Z"/>'
        '</svg>'
        '</a>'
        f'<a class="brand-product brand-wordmark" href="{kb_href}" '
        f'data-en-href="{root}index.html" data-zh-href="{root}README.zh-CN.html" '
        f'aria-label="{kb_title}" title="{kb_title}" '
        'data-en-title="KBoot home" data-zh-title="返回 KBoot 首页" '
        'data-en="KBoot" data-zh="KBoot">KBoot</a>'
        '</div>'
    )
    raw = raw.replace("<!--KUI_LAYOUT-->", "landing" if is_home else "docs")
    if "<!-- KB_SCROLLY_TUTORIAL -->" in raw:
        raw = raw.replace("<!-- KB_SCROLLY_TUTORIAL -->", render_scrolly_walkthrough(root, zh_mode, embedded=True))
    raw = raw.replace("<!--KUI_BRAND_LOCKUP-->", brand_lockup)
    raw = raw.replace("<!--KUI_TOPNAV-->", render_topnav(root, out_url))
    raw = raw.replace("<!--KUI_ACTIONS-->", render_lang_dropdown(root, out_url))
    raw = raw.replace("<!--KUI_SIDEBAR-->", render_sidebar(root, out_url, groups))
    raw = raw.replace("<!--KUI_LANDING-->", render_landing(root, zh_mode) if is_home else "")
    raw, has_labs = replace_lab_placeholders(raw, zh=zh_mode)
    raw = raw.replace("<!--KUI_EXTRA_HEAD-->", "")
    extra_scripts = f'<script src="{root}interactive_labs.js?v={LABS_VER}"></script>' if has_labs else ""
    raw = raw.replace("<!--KUI_EXTRA_SCRIPTS-->", extra_scripts)
    back_lbl = "返回顶部" if zh_mode else "Back to top"
    btt_fab = (
        f'<button type="button" id="k-btt-fab" class="k-btt-fab" data-back-top '
        f'aria-label="{back_lbl}" title="{back_lbl}" data-en-title="Back to top" data-zh-title="返回顶部" '
        f'aria-hidden="true" tabindex="-1">'
        '<svg class="k-btt-ring" viewBox="0 0 40 40" aria-hidden="true">'
        '<circle class="k-btt-ring-track" cx="20" cy="20" r="18.5"/>'
        '<circle class="k-btt-ring-fill" cx="20" cy="20" r="18.5"/>'
        '</svg>'
        '<svg class="k-btt-arrow" width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" '
        'stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">'
        '<path d="M8 12.5V3.5M4 7.5 8 3.5l4 4"/></svg></button>'
    )
    raw = raw.replace("<!--KUI_BTT_FAB-->", btt_fab)
    raw = raw.replace("<!--KUI_HERO-->", "")
    raw = raw.replace("<!--KUI_DOC_HEAD-->", "" if is_home else render_doc_head(root, out_url, src_rel, groups))
    raw = raw.replace("<!--KUI_SPEC_OPEN-->", render_spec_open(zh_mode) if is_home else "")
    raw = raw.replace("<!--KUI_SPEC_CLOSE-->", render_spec_close() if is_home else "")
    raw = raw.replace("<!--KUI_BODY_CLASS-->", " home-readme-body" if is_home else "")
    raw = raw.replace("<!--KUI_PAGER-->", "" if is_home else render_pager(root, out_url, groups))
    raw = raw.replace("<!--KUI_FOOTER-->", render_landing_footer(root, zh_mode, src_rel) if is_home else doc_footer)
    if sym_index is not None:
        raw = enhance_html_code_and_links(raw, root, out_url, zh_mode, sym_index, is_source_page=is_source_page)
    if not is_source_page:
        raw = optimize_tables_html(raw)
    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(raw)


def pandoc(args, pandoc_exe, stdin_text=None, src=None, out=None):
    cmd = [
        pandoc_exe, "--from", "gfm", "--to", "html5", "--standalone",
        "--template", os.path.join(SITE, "template.html"),
        "--lua-filter", os.path.join(SITE, "links.lua"),
        "--syntax-definition", os.path.join(SITE, "klang.xml"),
        "--syntax-definition", os.path.join(SITE, "kcl.xml"),
        "--syntax-definition", os.path.join(SITE, "tla.xml"),
        "--highlight-style", "tango",
    ] + ASSET_ARGS + args
    if src:
        cmd.append(src)
    if out:
        cmd += ["-o", out]
    p = subprocess.run(cmd, input=stdin_text, capture_output=True, text=True, encoding="utf-8")
    if p.returncode != 0:
        sys.stderr.write(p.stderr)
        raise SystemExit("pandoc failed on %s" % (src or out))
    for line in p.stderr.split("\n"):
        if line.strip() and "highlight-style" not in line:
            sys.stderr.write(line + "\n")
    return p.stdout


def locale_vars(root, out_rel):
    zh_mode = is_zh_page(out_rel)
    vars_list = [
        "--variable", "doclang=" + ("zh-CN" if zh_mode else "en"),
        "--variable", "pagelang=" + ("zh" if zh_mode else "en"),
    ]
    if out_rel in EN_TO_ZH:
        vars_list += ["--variable", "alt-zh=" + root + url_quote_rel(EN_TO_ZH[out_rel])]
        vars_list += ["--variable", "alt-en=" + root + url_quote_rel(out_rel)]
    elif out_rel in ZH_TO_EN:
        vars_list += ["--variable", "alt-en=" + root + url_quote_rel(ZH_TO_EN[out_rel])]
        vars_list += ["--variable", "alt-zh=" + root + url_quote_rel(out_rel)]
    return vars_list


def build_page(src_rel, out_rel, out_dir, pandoc_exe, groups, sym_index=None):
    src = os.path.join(ROOT, src_rel)
    out = os.path.join(out_dir, out_rel)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    text = open(src, encoding="utf-8").read()
    depth = out_rel.count("/")
    root = "../" * depth
    ptitle = title_of(text, os.path.basename(src_rel))
    tsuffix = "" if out_rel in ("index.html", "README.zh-CN.html") or ptitle.endswith("· KBoot") else " · KBoot"
    args = [
        "--toc", "--toc-depth", "3",
        "--metadata", "pagetitle=" + ptitle,
        "--variable", "titlesuffix=" + tsuffix,
        "--variable", "root=" + root,
        "--variable", "source=" + src_rel,
    ] + locale_vars(root, out_rel)
    pandoc(args, pandoc_exe, src=src, out=out)
    apply_kui_chrome(out, root, out_rel, src_rel, groups, sym_index=sym_index, is_source_page=False)


def build_source_page(src_rel, out_dir, pandoc_exe, groups, sym_index=None):
    src = os.path.join(ROOT, src_rel)
    out_rel = src_rel + ".html"
    out = os.path.join(out_dir, out_rel)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    text = open(src, encoding="utf-8").read()
    if src_rel.endswith(".k"):
        lang = "klang"
    elif src_rel.endswith(".kcl"):
        lang = "kcl"
    elif src_rel.endswith(".tla"):
        lang = "tla"
    elif src_rel.endswith(".rs"):
        lang = "rust"
    elif src_rel.endswith(".toml"):
        lang = "toml"
    else:
        lang = ""
    name = src_rel if "/" in src_rel else os.path.basename(src_rel)
    md = "# %s\n\n```%s\n%s\n```\n" % (name, lang, text.rstrip("\n"))
    depth = src_rel.count("/")
    root = "../" * depth
    args = [
        "--metadata", "pagetitle=" + name,
        "--variable", "titlesuffix= · KBoot",
        "--variable", "root=" + root,
        "--variable", "source=" + src_rel,
    ] + locale_vars(root, out_rel)
    html_text = pandoc(args, pandoc_exe, stdin_text=md)
    html_text = re.sub(r'(<pre\s+class="sourceCode\b)', r'\1 numberSource', html_text, count=1)
    html_text = re.sub(
        r'<span id="cb1-(\d+)"><a href="#cb1-\1" aria-hidden="true" tabindex="-1"></a>',
        r'<span id="L\1"><a class="k-ln" href="#L\1" tabindex="-1">\1</a>',
        html_text,
    )
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        f.write(html_text)
    apply_kui_chrome(out, root, out_rel, src_rel, groups, sym_index=sym_index, is_source_page=True)


class LinkScanner(HTMLParser):
    def __init__(self):
        super().__init__()
        self.hrefs = []
        self.ids = set()

    def handle_starttag(self, tag, attrs):
        d = dict(attrs)
        if "id" in d:
            self.ids.add(d["id"])
        if tag == "a" and "name" in d:
            self.ids.add(d["name"])
        if tag == "a" and "href" in d:
            self.hrefs.append(d["href"])
        if tag in ("img", "link", "script") and (d.get("src") or d.get("href")):
            self.hrefs.append(d.get("src") or d.get("href"))


def check(out_dir):
    pages = {}
    for dirpath, _, files in os.walk(out_dir):
        for f in files:
            if f.endswith(".html"):
                path = os.path.join(dirpath, f)
                s = LinkScanner()
                s.feed(open(path, encoding="utf-8").read())
                pages[os.path.normpath(path)] = s
    bad = 0
    for path, s in pages.items():
        for href in s.hrefs:
            if re.match(r"^[a-z][a-z0-9+.-]*:", href):
                continue
            target, _, frag = href.partition("#")
            target = target.partition("?")[0]
            frag = html.unescape(frag)
            if target == "":
                if frag and frag not in s.ids:
                    print("%s: missing fragment #%s" % (os.path.relpath(path, out_dir), frag))
                    bad += 1
                continue
            tpath = os.path.normpath(os.path.join(os.path.dirname(path), unquote(html.unescape(target))))
            if not os.path.exists(tpath):
                print("%s: missing target %s" % (os.path.relpath(path, out_dir), href))
                bad += 1
                continue
            if frag and tpath in pages and frag not in pages[tpath].ids:
                print("%s: missing fragment %s" % (os.path.relpath(path, out_dir), href))
                bad += 1
    print("%d pages, %d broken links" % (len(pages), bad))
    return bad == 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", default=os.path.join(ROOT, "build", "site"), help="output directory (default build/site)")
    ap.add_argument("--pandoc", default=shutil.which("pandoc") or "/opt/homebrew/bin/pandoc", help="pandoc executable")
    ap.add_argument("--check", action="store_true", help="verify every internal link of the built site")
    a = ap.parse_args()
    out_dir = os.path.abspath(a.out)
    if os.path.isdir(out_dir):
        shutil.rmtree(out_dir)
    os.makedirs(out_dir)

    for asset in ("style.css", "search.js", "site.js", "interactive_labs.js"):
        shutil.copy(os.path.join(SITE, asset), os.path.join(out_dir, asset))

    from generate_search import build_index

    def file_hash(fname):
        with open(os.path.join(SITE, fname), "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()[:10]

    global LABS_VER
    LABS_VER = file_hash("interactive_labs.js")

    ASSET_ARGS.extend([
        "--metadata", "searchfile=" + build_index(out_dir),
        "--metadata", "searchver=" + file_hash("search.js"),
        "--metadata", "stylever=" + file_hash("style.css"),
        "--metadata", "sitever=" + file_hash("site.js"),
    ])

    groups = build_sidebar_groups()
    sym_index = build_symbol_index(ROOT, SOURCES)
    built_pages = 0
    for src_rel, out_rel in PAGES:
        if os.path.exists(os.path.join(ROOT, src_rel)):
            build_page(src_rel, out_rel, out_dir, a.pandoc, groups, sym_index=sym_index)
            built_pages += 1
    for src_rel in SOURCES:
        build_source_page(src_rel, out_dir, a.pandoc, groups, sym_index=sym_index)
    for rel in COPIES:
        dst = os.path.join(out_dir, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy(os.path.join(ROOT, rel), dst)
    generate_dark_svgs(out_dir)
    open(os.path.join(out_dir, ".nojekyll"), "w").close()
    print("built %d pages and %d source pages into %s" % (built_pages, len(SOURCES), out_dir))
    if a.check:
        import verify_apis
        ok_links = check(out_dir)
        ok_apis = verify_apis.verify_all(ROOT)
        if not (ok_links and ok_apis):
            raise SystemExit(1)


if __name__ == "__main__":
    main()
