import std;
import kboot_cli from "..";

fn main() {
    var help: u8[>..] = [];
    kboot_cli::render_help(help);
    assert(find(help, "make:aggregate") >= 0);

    var agg: u8[>..] = [];
    kboot_cli::gen_aggregate_code("workspace", "Workspace", agg);
    assert(find(agg, "@kboot_ddd::Aggregate(\"Workspace\", \"workspace\")") >= 0);

    var ctrl: u8[>..] = [];
    kboot_cli::gen_controller_code("workspaces_ctrl", "/v1/workspaces", ctrl);
    assert(find(ctrl, "@kboot_http::Get(\"/v1/workspaces\")") >= 0);

    var mig: u8[>..] = [];
    kboot_cli::gen_migration_code("001", "create_workspaces", mig);
    assert(find(mig, "kboot_orm::run_migration(db, \"001\"") >= 0);

    var doc: u8[>..] = [];
    assert(kboot_cli::run_doctor(doc));
    assert(find(doc, "[  ok] kboot_orm") >= 0);

    print("kboot_cli tests passed");
}
