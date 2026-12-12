// KBoot CLI — Artisan-style developer tooling for KBoot DDD applications.
// Provides code generators for Bounded Contexts, Aggregates, Controllers, and Migrations,
// plus CLI command dispatch (`new`, `make:aggregate`, `make:controller`, `make:migration`, `doctor`).

namespace kboot_cli;

import std;
import os;
import kboot_ddd;
import kboot_config;
import kboot_orm;

fn render_help(out: u8[>..]&) {
    out.append("""
        KBoot CLI (Laravel-inspired DDD Framework for K)

        Usage:
          kboot <command> [arguments]

        Commands:
          new <app_name>                     Scaffold a new KBoot DDD project
          make:aggregate <context> <Name>    Generate a DDD Aggregate Root + Domain Events
          make:controller <Name>             Generate an HTTP Controller with @Get/@Post routes
          make:migration <version> <name>    Generate a versioned SQL migration module
          make:job <queue> <Name>            Generate a durable @Job worker module
          make:workflow <Name>               Generate a durable checkpointed @WorkflowDef module
          doctor                             Check KBoot environment & SQLite driver readiness
          version                            Print KBoot CLI version
          help                               Show this help
        """);
}

fn gen_aggregate_code(context: const u8[:], name: const u8[:], out: u8[>..]&) {
    format(out,
        "// DDD Aggregate Root: ", name, " (Bounded Context: ", context, ")\n",
        "namespace ", context, ";\n\n",
        "import std;\n",
        "import kboot_ddd;\n\n",
        "@kboot_ddd::Aggregate(\"", name, "\", \"", context, "\")\n",
        "struct ", name, " {\n",
        "    meta: kboot_ddd::AggregateMeta,\n",
        "    title: u8[..127] = \"\",\n",
        "}\n\n",
        "fn create_", context, "(title: const u8[:], ctx: const kboot_ddd::CorrelationContext&, events: kboot_ddd::EventCollector&) -> ", name, ", kboot_ddd::DomainError {\n",
        "    if trim(title).len == 0 {\n",
        "        return ", name, " { meta: kboot_ddd::AggregateMeta { .. }, title: \"\" }, kboot_ddd::err_validation(\"title\", \"title is required\");\n",
        "    }\n",
        "    let meta = kboot_ddd::aggregate_create(\"", context, "\");\n",
        "    let _ = kboot_ddd::collector_record(events, \"", context, ".created\", \"", name, "\", meta, ctx, \"{}\");\n",
        "    return ", name, " { meta: meta, title: kboot_ddd::clip(title, 127) }, kboot_ddd::ok_err();\n",
        "}\n");
}

fn gen_controller_code(name: const u8[:], route_prefix: const u8[:], out: u8[>..]&) {
    format(out,
        "// HTTP Interface Controller: ", name, "\n",
        "namespace ", name, ";\n\n",
        "import std;\n",
        "import kboot_http;\n\n",
        "@kboot_http::Get(\"", route_prefix, "\")\n",
        "fn index(req: kboot_http::Request&, resp: kboot_http::Response&) {\n",
        "    kboot_http::resp_json(resp, 200, \"{\\\"data\\\":[]}\");\n",
        "}\n\n",
        "@kboot_http::Post(\"", route_prefix, "\")\n",
        "fn store(req: kboot_http::Request&, resp: kboot_http::Response&) {\n",
        "    kboot_http::resp_json(resp, 201, req.body[..]);\n",
        "}\n");
}

fn gen_migration_code(version: const u8[:], name: const u8[:], out: u8[>..]&) {
    format(out,
        "// KBoot Migration ", version, ": ", name, "\n",
        "import kboot_orm;\n",
        "import kboot_ddd;\n\n",
        "fn migrate_", version, "(db: const kboot_orm::Db&) -> bool, kboot_ddd::DomainError {\n",
        "    return kboot_orm::run_migration(db, \"", version, "\", \"", name, "\", \"\"\"\n",
        "        -- Write SQL DDL here\n",
        "        \"\"\");\n",
        "}\n");
}

fn gen_job_code(queue: const u8[:], name: const u8[:], out: u8[>..]&) {
    format(out,
        "// KBoot Durable Job: ", name, " (Queue: ", queue, ")\n",
        "import std;\n",
        "import kboot_ddd;\n",
        "import kboot_orm;\n",
        "import kboot_queue;\n\n",
        "@kboot_queue::Job(\"", queue, "\", 3)\n",
        "fn handle_", name, "(db: const kboot_orm::Db&, job: kboot_queue::ClaimedJob, payload: const u8[:]) -> kboot_ddd::DomainError {\n",
        "    if payload.len == 0 {\n",
        "        let _, err = kboot_queue::job_fail(db, job, \"empty payload\", 1000);\n",
        "        return err;\n",
        "    }\n",
        "    return kboot_queue::job_complete(db, job);\n",
        "}\n");
}

fn gen_workflow_code(name: const u8[:], out: u8[>..]&) {
    format(out,
        "// KBoot Durable Workflow: ", name, "\n",
        "import std;\n",
        "import kboot_ddd;\n",
        "import kboot_orm;\n",
        "import kboot_workflow;\n\n",
        "@kboot_workflow::WorkflowDef(\"", name, "\", 1)\n",
        "fn run_", name, "(db: const kboot_orm::Db&, workflow_id: const u8[:]) -> bool {\n",
        "    var step1_out: u8[>..] = [];\n",
        "    let ok1 = kboot_workflow::wf_step(db, workflow_id, \"step_1\", step1_out) { res =>\n",
        "        res.append(\"{\\\"done\\\":true}\");\n",
        "        true\n",
        "    };\n",
        "    if !ok1 { return false; }\n",
        "    var sig_payload: u8[>..] = [];\n",
        "    if !kboot_workflow::wf_wait_signal(db, workflow_id, \"approval\", sig_payload) {\n",
        "        return false;\n",
        "    }\n",
        "    let _ = kboot_workflow::wf_complete(db, workflow_id, sig_payload[..]);\n",
        "    return true;\n",
        "}\n");
}

fn run_doctor(out: u8[>..]&) -> bool {
    var db, err = kboot_orm::db_open_sqlite(":memory:");
    if kboot_ddd::is_err(err) {
        format(out, "[FAIL] sqlite3 driver: ", err.message[..], "\n");
        return false;
    }
    defer kboot_orm::db_close(db);
    let e2 = kboot_orm::init_framework_tables(db);
    if kboot_ddd::is_err(e2) {
        format(out, "[FAIL] framework tables: ", e2.message[..], "\n");
        return false;
    }
    out.append("[  ok] kboot_ddd kernel\n");
    out.append("[  ok] kboot_orm native SQLite3 WAL + outbox tables\n");
    out.append("[  ok] kboot_cli ready\n");
    return true;
}

fn scaffold_project(dir: const u8[:], app_name: const u8[:], out: u8[>..]&) -> bool {
    let _ = make_dir(dir);
    let _ = make_dir(str(dir, "/domain"));
    let _ = make_dir(str(dir, "/application"));
    let _ = make_dir(str(dir, "/infrastructure"));
    let _ = make_dir(str(dir, "/interfaces"));
    let _ = make_dir(str(dir, "/tests"));

    var kcl_text: u8[>..] = [];
    format(kcl_text,
        "package {\n    name = \"", app_name, "\"\n    version = \"0.1.0\"\n    license = \"MIT\"\n    edition = \"2026\"\n}\n",
        "toolchain { version = \">=0.4.0\" }\n",
        "dependencies {}\n",
        "build { entry = \"main.k\" output = \"build\" }\n",
        "test { directory = \"tests\" }\n");
    if !write_file(str(dir, "/k.kcl"), kcl_text[..]) { return false; }

    var agg_code: u8[>..] = [];
    gen_aggregate_code("core", "Workspace", agg_code);
    if !write_file(str(dir, "/domain/workspace.k"), agg_code[..]) { return false; }

    format(out, "Scaffolded KBoot DDD project `", app_name, "` in ", dir, "\n");
    return true;
}
