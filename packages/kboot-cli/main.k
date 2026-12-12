// Standalone KBoot Artisan CLI Executable (`k build packages/kboot-cli/main.k -o build/kboot`).
import std;
import os;
import kboot_cli from ".";

fn main() {
    let argc = arg_count();
    var out: u8[>..] = [];
    if argc < 2 {
        kboot_cli::render_help(out);
        write_stdout(out[..]);
        return;
    }
    var cmd: u8[>..] = [];
    arg(1, cmd);

    if cmd[..] == "help" || cmd[..] == "--help" || cmd[..] == "-h" {
        kboot_cli::render_help(out);
        write_stdout(out[..]);
        return;
    }
    if cmd[..] == "version" || cmd[..] == "--version" {
        write_stdout("kboot 0.2.0 (Laravel-inspired DDD Framework for K)\n");
        return;
    }
    if cmd[..] == "doctor" {
        let ok = kboot_cli::run_doctor(out);
        write_stdout(out[..]);
        exit(if ok { 0 } else { 1 });
    }
    if cmd[..] == "new" && argc >= 3 {
        var name: u8[>..] = []; arg(2, name);
        var dir: u8[>..] = [];
        if argc >= 4 { arg(3, dir); } else { dir.append(name[..]); }
        let ok = kboot_cli::scaffold_project(dir[..], name[..], out);
        write_stdout(out[..]);
        exit(if ok { 0 } else { 1 });
    }
    if cmd[..] == "make:aggregate" && argc >= 4 {
        var ctx: u8[>..] = []; arg(2, ctx);
        var name: u8[>..] = []; arg(3, name);
        kboot_cli::gen_aggregate_code(ctx[..], name[..], out);
        write_stdout(out[..]);
        return;
    }
    if cmd[..] == "make:controller" && argc >= 3 {
        var name: u8[>..] = []; arg(2, name);
        var prefix: u8[>..] = [];
        if argc >= 4 { arg(3, prefix); } else { format(prefix, "/v1/", name[..]); }
        kboot_cli::gen_controller_code(name[..], prefix[..], out);
        write_stdout(out[..]);
        return;
    }
    if cmd[..] == "make:migration" && argc >= 4 {
        var ver: u8[>..] = []; arg(2, ver);
        var name: u8[>..] = []; arg(3, name);
        kboot_cli::gen_migration_code(ver[..], name[..], out);
        write_stdout(out[..]);
        return;
    }
    if cmd[..] == "make:job" && argc >= 4 {
        var q: u8[>..] = []; arg(2, q);
        var name: u8[>..] = []; arg(3, name);
        kboot_cli::gen_job_code(q[..], name[..], out);
        write_stdout(out[..]);
        return;
    }
    if cmd[..] == "make:workflow" && argc >= 3 {
        var name: u8[>..] = []; arg(2, name);
        kboot_cli::gen_workflow_code(name[..], out);
        write_stdout(out[..]);
        return;
    }

    format(out, "Unknown or incomplete command: ", cmd[..], "\n\n");
    kboot_cli::render_help(out);
    write_stderr(out[..]);
    exit(2);
}
