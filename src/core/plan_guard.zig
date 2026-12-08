//! Execution-time restrictions for read-only Plan exploration.
const plan = @import("plan.zig");
const tools = @import("tools.zig");
const plan_launch = @import("tools/plan_launch.zig");

/// Plugin tools are decided per tool, by `plugin.Spec.plan`; see `allowsPlugin`.
pub fn allowsKind(kind: tools.Kind) bool {
    return switch (kind) {
        .read, .grep, .find, .ls, .ask, .todo_read => true,
        .bash => @import("builtin").os.tag == .windows,
        else => false,
    };
}

/// Whether Pi keeps the named plugin tool active in Plan mode. Pi's plan
/// extension activates only read, bash, grep, find and ls, so extension tools
/// are off; an unknown name is never allowed.
pub fn allowsPlugin(name: []const u8) bool {
    const index = tools.plugin.indexOf(name) orelse return false;
    return tools.plugin.table[index].plan;
}

/// `pi-plan@0.1.1`'s `tool_call` reasons, verbatim: the write/edit block
/// (`.pi-ref/packages/pi-plan@0.1.1/extensions/plan/index.ts:170`) and the two
/// `checkCommand` refusals (`src/safety.ts:283`, `:289`). Pi returns the reason
/// as the tool result, so these strings are what the model reads.
pub const edit_write_reason = "Plan mode active. File modifications blocked. Use /plan to disable.";
pub const not_allowlisted_prefix = "Plan mode: command not in allowlist. Use /plan to disable.\nBlocked: ";

/// Why `check` refuses `args`, in the package's words. Owned by `alloc`.
pub fn reasonFor(alloc: @import("std").mem.Allocator, args: tools.Call.Args) ![]u8 {
    if (args == .bash) {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ not_allowlisted_prefix, args.bash.cmd });
    }
    return alloc.dupe(u8, edit_write_reason);
}

const std = @import("std");

pub fn check(mode: plan.Mode, args: tools.Call.Args) !void {
    if (mode != .plan) return;
    if (args == .plugin) {
        if (!allowsPlugin(args.plugin.name)) return error.PlanReadOnly;
        return;
    }
    if (!allowsKind(@import("std").meta.activeTag(args))) return error.PlanReadOnly;
    // Pi's plan extension keeps only read, bash, grep, find and ls: `powershell` is inactive.
    if (args == .bash and args.bash.pi_powershell) return error.PlanReadOnly;
    if (args == .bash) plan_launch.validate(args.bash) catch return error.PlanReadOnly;
}

test "Plan guard admits only trusted literal shell reads and rejects other effects" {
    const safe: tools.Call.Args = .{ .bash = .{ .cmd = "Get-Content -LiteralPath 'file.txt' -Raw" } };
    if (@import("builtin").os.tag == .windows) {
        try check(.plan, safe);
    } else {
        try std.testing.expectError(error.PlanReadOnly, check(.plan, safe));
    }
    const unsafe = [_]tools.Call.Args{
        .{ .bash = .{ .cmd = "Set-Content file.txt changed" } },
        .{ .bash = .{ .cmd = "Get-Content file.txt; Set-Content file.txt changed" } },
        .{ .bash = .{ .cmd = "Get-Content file.txt", .env = &.{.{ .key = "PSModulePath", .val = "." }} } },
        .{ .bash = .{ .cmd = "Get-Content file.txt", .cwd = "Registry::HKEY_CURRENT_USER" } },
        .{ .write = .{ .path = "file.txt", .content = "changed" } },
        .{ .todo_write = .{ .todos = &.{} } },
        .{ .mcp = .{ .server = "bmcp", .tool = "write", .args_json = "{}" } },
        .{ .plugin = .{ .name = "web_fetch", .args_json = "{}" } },
        .{ .plugin = .{ .name = "unknown_plugin" } },
    };
    for (unsafe) |args| try std.testing.expectError(error.PlanReadOnly, check(.plan, args));
    try check(.normal, unsafe[0]);
    try check(.execute, unsafe[0]);
}

test "Plan guard: Pi's powershell is never allowed in Plan mode, grep, find and ls are" {
    try std.testing.expectError(error.PlanReadOnly, check(.plan, .{ .bash = .{ .cmd = "Get-Content x", .pi_powershell = true } }));
    try check(.plan, .{ .ls = .{} });
    try check(.plan, .{ .find = .{ .name = "*.ts" } });
    try check(.plan, .{ .grep = .{ .pattern = "x" } });
}
