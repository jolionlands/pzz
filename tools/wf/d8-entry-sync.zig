// Test-only entry suffix. The build helper appends this to a byte-exact copy
// of runtime.zig in a NEW temporary module, leaving production files untouched.
// This gives a real console executable access to the existing deterministic
// TuiHooks.live selector, without adding a product flag or exporting runtime APIs.
pub fn main(init: std.process.Init) !void {
    iog.init(init.io);
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    var env = try config.Env.fromProcess(a);
    defer env.deinit(a);
    var command = cli.parse(a, iog.cwd(), argv[1..], env) catch |err| {
        const message = try report.cli(a, "parse arguments", err);
        try iog.stderrWrite(message);
        std.process.exit(cli.exitCodeFor(err));
    };
    defer command.deinit(a);
    if (command != .run or command.run.mode != .tui) return error.D8SyncHarnessRequiresTui;
    try iog.stderrWrite("D8 deterministic selector: TuiHooks.live=false; console stdin retained\n");
    const sid = execWithIoTuiHooks(a, command.run, null, null, .{}, .{ .live = false }) catch |err| {
        const message = try report.cli(a, "run command", err);
        try iog.stderrWrite(message);
        std.process.exit(1);
    };
    a.free(sid);
}
