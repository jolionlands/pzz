//! Application layer: CLI parsing, config, and runtime orchestration.
const std = @import("std");
const iog = @import("iog");

pub const acp = @import("app/acp.zig");
pub const args = @import("app/args.zig");
pub const child = @import("app/child.zig");
pub const cli = @import("app/cli.zig");
pub const config = @import("app/config.zig");
pub const report = @import("app/report.zig");
pub const runtime = @import("app/runtime.zig");
pub const session_export = @import("app/session_export.zig");
pub const update = @import("app/update.zig");

pub fn run(init: std.process.Init) !void {
    const minimal = init.minimal;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const alloc = arena.allocator();
    const argv = try minimal.args.toSlice(alloc);
    // P20: the child agent mode is read before anything else. It is not a
    // command line a person writes: the parent starts the child with it, and
    // the argument parser knows no `--child`.
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "--child")) {
        try child.run(alloc, argv);
        return;
    }
    var env = try config.Env.fromProcess(alloc);
    defer env.deinit(alloc);

    var project_switch: cli.ProjectSwitch = .{ .alloc = std.heap.page_allocator };
    defer if (project_switch.take()) |target| target.deinit(project_switch.alloc);
    var active: ?cli.ProjectSwitch.Target = null;
    defer if (active) |target| target.deinit(project_switch.alloc);
    while (true) {
        if (active) |target| try std.process.setCurrentDir(iog.get(), target.dir);
        // Turns run on successive threads and need to free each other's
        // buffers. Keep the command allocator independent of the startup arena.
        try runCommand(@import("app/command_alloc.zig").allocator, argv[1..], env, &project_switch, if (active) |target| target.session else null);
        const next = project_switch.take() orelse break;
        // The watchdog cache is keyed by profile and can outlive the session.
        // Its working directory and the two UI histories belong to the old project.
        @import("app/subagents_cmds.zig").clear();
        @import("app/spark.zig").setStartupNotice("");
        @import("core/tools/plugins/web_access_activity.zig").clear();
        if (active) |target| target.deinit(project_switch.alloc);
        active = next;
    }
}

fn runCommand(alloc: std.mem.Allocator, argv: []const []const u8, env: config.Env, project_switch: *cli.ProjectSwitch, session: ?cli.ProjectSwitch.Session) !void {
    var cmd = cli.parseForProject(alloc, iog.cwd(), argv, env, project_switch, session) catch |err| {
        if (err == error.OutOfMemory) return err;
        const msg = try report.cli(alloc, "parse arguments", err);
        defer alloc.free(msg);
        // The agent starts a session with this flag first (`acp.zig`) and passes the reason on.
        if (argv.len != 0 and std.mem.eql(u8, argv[0], "--acp-session")) try acp.sayFailed(alloc, msg);
        // The error goes to stderr. stdout stays clean, so a script that
        // captures it (`KEY=$(pz ...)`) never reads an error text.
        try iog.stderrWrite(msg);
        std.process.exit(cli.exitCodeFor(err));
    };
    defer cmd.deinit(alloc);

    switch (cmd) {
        .help => |txt| try iog.stdoutWrite(txt),
        .version => |txt| try iog.stdoutWrite(txt),
        .changelog => |txt| try iog.stdoutWrite(txt),
        .list_models => |txt| try iog.stdoutWrite(txt),
        .inspect_profile => |txt| {
            try iog.stdoutWrite(txt);
            try iog.stdoutWrite("\n");
        },
        .upgrade => {
            const outcome = try update.runOutcome(alloc, env.home);
            defer outcome.deinit(alloc);
            try iog.stdoutWrite(outcome.msg);
        },
        .export_session => |req| {
            var diagnostic: session_export.Diagnostic = .{};
            const out_path = session_export.exportSessionDiagnostic(alloc, req, &diagnostic) catch |err| {
                if (err == error.OutOfMemory) return err;
                const msg = try diagnostic.formatAlloc(alloc, req, err);
                defer alloc.free(msg);
                try iog.stderrWrite(msg);
                std.process.exit(1);
            };
            defer alloc.free(out_path);
            const line = try std.fmt.allocPrint(alloc, "Exported to: {s}\n", .{out_path});
            defer alloc.free(line);
            try iog.stdoutWrite(line);
        },
        .acp => |agent| {
            const exe = try iog.selfExePathAlloc(alloc);
            defer alloc.free(exe);
            var in_buf: [16 * 1024]u8 = undefined;
            var in = iog.stdinReader(&in_buf);
            var out_buf: [16 * 1024]u8 = undefined;
            var out = iog.stdoutWriter(&out_buf);
            try acp.serve(alloc, &in.interface, &out.interface, .{ .exe = exe, .args = argv, .images = agent.images });
        },
        .run => |run_cmd| {
            const sid = runtime.exec(alloc, run_cmd) catch |err| {
                if (err == error.OutOfMemory) return err;
                const exit = runExit(err);
                if (exit.report) {
                    // Pi names the model it could not find (`cli/args.js`, the
                    // `--model` resolution), so pz says the same thing.
                    // A Pi-profile run also answers a `--session` that matches
                    // nothing with Pi's one line (`main.js:308-326`, UX-03).
                    const msg = if (err == error.ModelNotFound)
                        try cli.modelNotFoundMsg(alloc, run_cmd.cfg.model)
                    else if (err == error.SessionNotFound and run_cmd.profile != null)
                        (try cli.sessionMissMsg(alloc, run_cmd.session)) orelse
                            try report.cli(alloc, "run command", err)
                    else
                        try report.cli(alloc, "run command", err);
                    defer alloc.free(msg);
                    if (run_cmd.mode == .acp) try acp.sayFailed(alloc, msg);
                    // The error goes to stderr, for the same reason as above.
                    try iog.stderrWrite(msg);
                }
                std.process.exit(exit.code);
            };
            alloc.free(sid);
        },
    }
}

test "CLI-01 the model-not-found message is the one pi prints" {
    const a = std.testing.allocator;
    const msg = try cli.modelNotFoundMsg(a, "nosuchmodel");
    defer a.free(msg);
    try std.testing.expectEqualStrings(
        "Error: Model \"nosuchmodel\" not found. Use --list-models to see available models.\n",
        msg,
    );
}

/// What the process does with an error from the run command: its exit status, and whether the error is still
/// to be reported on stderr. Pi print mode has already written Pi's own text for its failure (print-mode.js:115-117),
/// so a second report would add a line Pi never prints; the status is 1, as in Pi.
pub const RunExit = struct { code: u8, report: bool };

pub fn runExit(err: anyerror) RunExit {
    if (err == error.PiPrintFailed) return .{ .code = 1, .report = false };
    // The session store named the file it could not write; a second report
    // would only repeat it.
    if (err == error.SessionFlushFailed) return .{ .code = 1, .report = false };
    return .{ .code = 1, .report = true };
}

test "SESSION-OOM: a session publish that failed ends the run with 1 and no second report" {
    const exit = runExit(error.SessionFlushFailed);
    try std.testing.expectEqual(@as(u8, 1), exit.code);
    // The session store named the file it could not write; a second report
    // would only repeat it.
    try std.testing.expect(!exit.report);
}

test "c05b-r5 print exit plumbing: a failed Pi print exits 1 without a second report, other run errors exit 1 and are reported" {
    const a = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    for ([_]anyerror{ error.PiPrintFailed, error.ProviderStopped, error.EmptyPrompt }) |err| {
        const exit = runExit(err);
        try out.writer.print("{s}: exit={d} report={}\n", .{ @errorName(err), exit.code, exit.report });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "PiPrintFailed: exit=1 report=false
        \\ProviderStopped: exit=1 report=true
        \\EmptyPrompt: exit=1 report=true
        \\"
    ).expectEqual(out.written());
}
