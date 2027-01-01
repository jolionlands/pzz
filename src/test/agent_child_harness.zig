//! Test harness: child agent RPC protocol scenarios.
const builtin = @import("builtin");
const std = @import("std");
const agent = @import("core_agent").agent;
const iog = @import("iog");

const Mode = enum {
    hello,
    echo,
    mismatch,
    empty_hash,
    invalid_hash,
    fd_report,
    fd_report_before_close,
    pgid_report,
    stdout_noise,
    usage,
    oversize,
    ignore_input,
    silent,
    refine,
    echo_def,
    scripted,
    exit_on_run,
    /// PZZ-24: the child edits and commits a file in its own working
    /// directory, so two children can edit the same path in two worktrees.
    edit,
};

/// The path the `edit` child changes, in whatever directory the child was
/// started in: a `worktree: true` child writes it inside its worktree.
const shared_file = "shared.txt";

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const alloc = arena.allocator();
    iog.init(init.io);
    const argv = try init.minimal.args.toSlice(alloc);
    if (argv.len != 5) return error.InvalidArgs;

    const mode = std.meta.stringToEnum(Mode, argv[1]) orelse return error.InvalidArgs;
    const agent_id = argv[2];
    const pol_hash = argv[3];
    // POSIX: decimal fd from argv. Windows: fd_t is a Win32 HANDLE, so the
    // parent passes the raw handle value as a decimal string (windows-port
    // phase 4 will switch to proper inheritable-handle plumbing).
    // The standalone hello test (build.zig) passes "1" to mean stdout — the
    // POSIX fd convention. Literal 1 is never a valid Win32 HANDLE (kernel
    // handles are 4-byte aligned), so @ptrFromInt(1) made every RPC write
    // fail with error.WriteFailed. Map "1" to the real stdout handle.
    const rpc_fd: std.posix.fd_t = if (builtin.os.tag == .windows)
        if (std.mem.eql(u8, argv[4], "1"))
            std.Io.File.stdout().handle
        else
            @ptrFromInt(try std.fmt.parseInt(usize, argv[4], 10))
    else
        try std.fmt.parseInt(std.posix.fd_t, argv[4], 10);
    if (mode != .fd_report_before_close) try agent.closeInheritedFds(rpc_fd);

    const rpc_file: std.Io.File = .{ .handle = rpc_fd, .flags = .{ .nonblocking = false } };
    var rpc_buf: [4096]u8 = undefined;
    var rpc = rpc_file.writerStreaming(iog.get(), &rpc_buf);

    try writeHello(alloc, &rpc.interface, 1, agent_id, switch (mode) {
        .mismatch => try mutateHashAlloc(alloc, pol_hash),
        .empty_hash => "",
        .invalid_hash => try invalidHashAlloc(alloc, pol_hash),
        else => pol_hash,
    });
    if (mode == .hello or mode == .mismatch or mode == .empty_hash or mode == .invalid_hash) return;
    if (mode == .ignore_input) {
        // Give even a broken blocking sender a bounded escape path.
        try iog.sleepNs(5 * std.time.ns_per_s);
        return;
    }

    var seq: u32 = 2;
    var held: ?struct { id: []const u8, refuses: bool } = null;
    const stdin_file = std.Io.File.stdin();
    // Match the RPC frame limit, including room for the newline delimiter.
    const stdin_buf = try alloc.alloc(u8, agent.max_frame_len + 1);
    var stdin = stdin_file.readerStreaming(iog.get(), stdin_buf);
    while (try readFrameAlloc(alloc, &stdin.interface)) |frame| {
        switch (frame.msg) {
            .hello => {},
            .run => |run| {
                if (mode == .scripted) {
                    // Work that is not committed yet when the child ends.
                    if (std.mem.indexOf(u8, run.prompt, "WRITE") != null) try iog.writeFile(iog.cwd(), shared_file, run.prompt);
                    if (std.mem.indexOf(u8, run.prompt, "DIE") != null) return;
                    if (std.mem.indexOf(u8, run.prompt, "HANG") != null) continue;
                    if (std.mem.indexOf(u8, run.prompt, "REFUSE") != null or std.mem.endsWith(u8, run.model orelse "", "/refuses")) {
                        try writeFrame(alloc, &rpc.interface, seq, .{ .err = .{
                            .id = run.id,
                            .code = "provider",
                            .message = "503: {\"message\":\"No providers with tools available\",\"type\":\"invalid_request_error\"}",
                        } });
                        seq += 1;
                        continue;
                    }
                }
                // These two wait for a message of the person first.
                if (mode == .scripted) if (run.model) |name| if (std.mem.endsWith(u8, name, "/refuses-late") or std.mem.endsWith(u8, name, "/waits")) {
                    held = .{ .id = try alloc.dupe(u8, run.id), .refuses = std.mem.endsWith(u8, name, "/refuses-late") };
                    continue;
                };
                switch (mode) {
                    .exit_on_run => return,
                    .edit => {
                        // PZZ-24: the child writes and commits `shared.txt` in
                        // the directory it was started in and answers with the
                        // task it was given. Two of these in two worktrees
                        // change the same path and each answers whole.
                        try writeAndCommitShared(alloc, run.prompt);
                        const txt = try std.fmt.allocPrint(alloc, "edited:{s}", .{run.prompt});
                        try writeFrame(alloc, &rpc.interface, seq, .{
                            .out = .{
                                .id = run.id,
                                .kind = .info,
                                .text = txt,
                            },
                        });
                        seq += 1;
                        try writeFrame(alloc, &rpc.interface, seq, .{
                            .done = .{
                                .id = run.id,
                                .stop = .done,
                            },
                        });
                        seq += 1;
                    },
                    .silent => {
                        // The child keeps working and answers nothing: the
                        // parent's run stays open until it stops the child.
                    },
                    .stdout_noise => {
                        // Write tool output to stdout (should not corrupt RPC).
                        const stdout_file = std.Io.File.stdout();
                        try stdout_file.writeStreamingAll(iog.get(), "TOOL_OUTPUT_NOISE\n");
                        try stdout_file.writeStreamingAll(iog.get(), "{\"garbage\":true}\n");

                        // RPC response goes through dedicated fd.
                        const txt = try std.fmt.allocPrint(alloc, "rpc:{s}", .{run.prompt});
                        try writeFrame(alloc, &rpc.interface, seq, .{
                            .out = .{
                                .id = run.id,
                                .kind = .info,
                                .text = txt,
                            },
                        });
                        seq += 1;
                        try writeFrame(alloc, &rpc.interface, seq, .{
                            .done = .{
                                .id = run.id,
                                .stop = .done,
                            },
                        });
                        seq += 1;
                    },
                    .oversize => {
                        // Send an out frame with text > max_frame_len.
                        const big = try alloc.alloc(u8, agent.max_frame_len + 1);
                        @memset(big, 'X');
                        try writeFrame(alloc, &rpc.interface, seq, .{
                            .out = .{
                                .id = run.id,
                                .kind = .info,
                                .text = big,
                            },
                        });
                        seq += 1;
                    },
                    else => {
                        if (mode == .usage) {
                            try writeFrame(alloc, &rpc.interface, seq, .{ .usage = .{ .id = run.id, .usage = .{ .input = 7, .output = 3, .cache_read = 2, .cache_write = 1, .cost_micro_usd = 1500 } } });
                            seq += 1;
                            try writeFrame(alloc, &rpc.interface, seq, .{ .usage = .{ .id = run.id, .usage = .{ .input = 5, .output = 2, .cache_read = 1, .cost_micro_usd = 500 } } });
                            seq += 1;
                        }
                        const txt = switch (mode) {
                            .echo, .usage => try std.fmt.allocPrint(alloc, "echo:{s}", .{run.prompt}),
                            .scripted => if (std.mem.indexOf(u8, run.prompt, "SAY:")) |at| blk: {
                                const rest = run.prompt[at + "SAY:".len ..];
                                break :blk try alloc.dupe(u8, rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len]);
                            } else try std.fmt.allocPrint(alloc, "{s}|{s}|{s}", .{ run.model orelse "", run.thinking orelse "", run.exclude_tools orelse "" }),
                            .fd_report, .fd_report_before_close => try listOpenFdsAlloc(alloc),
                            .pgid_report => try pgidReportAlloc(alloc),
                            .refine => try refineAnswerAlloc(alloc, run.prompt),
                            .echo_def => try std.fmt.allocPrint(alloc, "def|{s}|{s}|{s}|{s}|{s}", .{
                                run.profile orelse "",
                                run.model orelse "",
                                run.thinking orelse "",
                                run.system_prompt_mode orelse "",
                                run.system_prompt orelse "",
                            }),
                            else => unreachable,
                        };
                        try writeFrame(alloc, &rpc.interface, seq, .{
                            .out = .{
                                .id = run.id,
                                .kind = .info,
                                .text = txt,
                            },
                        });
                        seq += 1;
                        try writeFrame(alloc, &rpc.interface, seq, .{
                            .done = .{
                                .id = run.id,
                                .stop = .done,
                            },
                        });
                        seq += 1;
                    },
                }
            },
            .cancel => |cancel| {
                try writeFrame(alloc, &rpc.interface, seq, .{
                    .done = .{
                        .id = cancel.id,
                        .stop = .canceled,
                    },
                });
                seq += 1;
            },
            .steer => |steer| if (held) |now| {
                if (now.refuses) try writeFrame(alloc, &rpc.interface, seq, .{ .err = .{
                    .id = now.id,
                    .code = "provider",
                    .message = "503: {\"message\":\"No providers with tools available\",\"type\":\"invalid_request_error\"}",
                } }) else {
                    try writeFrame(alloc, &rpc.interface, seq, .{ .out = .{ .id = now.id, .kind = .info, .text = try std.fmt.allocPrint(alloc, "heard: {s}", .{steer.text}) } });
                    seq += 1;
                    try writeFrame(alloc, &rpc.interface, seq, .{ .done = .{ .id = now.id, .stop = .done } });
                }
                seq += 1;
            } else {
                // P20: the parent hands the running child a message. The
                // harness answers with the text it received, so a test can
                // see that the steer reached the child.
                const txt = try std.fmt.allocPrint(alloc, "steer:{s}", .{steer.text});
                try writeFrame(alloc, &rpc.interface, seq, .{
                    .out = .{
                        .id = steer.id,
                        .kind = .info,
                        .text = txt,
                    },
                });
                seq += 1;
            },
            else => return error.UnexpectedMsg,
        }
    }
}

fn writeHello(
    alloc: std.mem.Allocator,
    rpc: anytype,
    seq: u32,
    agent_id: []const u8,
    pol_hash: []const u8,
) !void {
    try writeFrame(alloc, rpc, seq, .{
        .hello = .{
            .role = .child,
            .agent_id = agent_id,
            .policy_hash = pol_hash,
        },
    });
}

fn writeFrame(alloc: std.mem.Allocator, rpc: anytype, seq: u32, msg: agent.Msg) !void {
    const raw = try agent.encodeLineAlloc(alloc, .{
        .protocol_version = agent.protocol_version,
        .seq = seq,
        .msg = msg,
    });
    defer alloc.free(raw);
    try rpc.writeAll(raw);
    try rpc.flush();
}

fn readFrameAlloc(alloc: std.mem.Allocator, stdin: anytype) !?agent.Frame {
    // takeDelimiter consumes the '\n' it stops at. takeDelimiterExclusive
    // leaves the delimiter in the buffer, so the next read starts on it and
    // returns an empty line instead of the next frame.
    const raw = (stdin.takeDelimiter('\n') catch |err| return err) orelse return null;
    const parsed = try agent.decodeSlice(alloc, raw);
    return parsed.value;
}

/// PZZ-24: write `shared.txt` next to the child's own working directory with
/// the task as its content, then commit it there. Nothing else in the
/// repository is touched: the child works where it was started.
fn writeAndCommitShared(alloc: std.mem.Allocator, prompt: []const u8) !void {
    try iog.writeFile(iog.cwd(), shared_file, prompt);
    try gitOk(alloc, &.{ "git", "add", "-A" });
    const message = try std.fmt.allocPrint(alloc, "child: {s}", .{prompt});
    try gitOk(alloc, &.{ "git", "commit", "-q", "-m", message });
}

/// One `git` call in the child's own directory; anything but a clean exit is
/// the child's failure, so the parent's run reports it instead of an edit.
fn gitOk(alloc: std.mem.Allocator, argv: []const []const u8) !void {
    const ran = try std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .create_no_window = true,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    defer alloc.free(ran.stdout);
    defer alloc.free(ran.stderr);
    switch (ran.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.debug.print("child harness: {s} failed: {s}\n", .{ argv[1], ran.stderr });
    return error.GitFailed;
}

fn mutateHashAlloc(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out = try alloc.dupe(u8, raw);
    out[0] = if (out[0] == '0') '1' else '0';
    return out;
}

fn invalidHashAlloc(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out = try alloc.dupe(u8, raw);
    out[0] = 'x';
    return out;
}

fn listOpenFdsAlloc(alloc: std.mem.Allocator) ![]u8 {
    if (builtin.os.tag == .windows) {
        // /proc-style fd enumeration is POSIX-only; the agent-child harness
        // report carries a stub on windows (windows-port phase 1).
        return alloc.dupe(u8, "fd_scan_unsupported");
    }
    // Enumerate the actual descriptor table: a full suite can give the RPC
    // pipe a descriptor above 63. Do not report the probe's own directory fd.
    const dir = try std.Io.Dir.openDirAbsolute(iog.get(), "/dev/fd", .{ .iterate = true });
    defer dir.close(iog.get());
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var first = true;
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        const fd = try std.fmt.parseInt(std.posix.fd_t, entry.name, 10);
        if (fd == dir.handle) continue;
        switch (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.GETFD, @as(c_int, 0)))) {
            .SUCCESS => {},
            .BADF => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
        if (!first) try out.append(alloc, ',');
        first = false;
        try out.print(alloc, "{d}", .{fd});
    }
    return out.toOwnedSlice(alloc);
}

/// P20-A: the answer of `/subagents-refine`'s proposal child: one edit that
/// cites the first evidence id of the packet in the task (`"id": "<id>"`).
fn refineAnswerAlloc(alloc: std.mem.Allocator, prompt: []const u8) ![]u8 {
    const marker = "\"id\": \"";
    const at = std.mem.indexOf(u8, prompt, marker) orelse return alloc.dupe(u8, "no evidence id in the task");
    const rest = prompt[at + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return alloc.dupe(u8, "no evidence id in the task");
    return std.fmt.allocPrint(
        alloc,
        "```json\n{{\"summary\":\"Be brief.\",\"edits\":[{{\"title\":\"Brevity\",\"guidance\":\"Answer in one short paragraph.\"," ++
            "\"rationale\":\"The recent run was too long.\",\"evidenceIds\":[\"{s}\"]}}],\"residualRisks\":[]}}\n```",
        .{rest[0..end]},
    );
}

fn pgidReportAlloc(alloc: std.mem.Allocator) ![]u8 {
    if (builtin.os.tag == .windows) return alloc.dupe(u8, "pid=0 pgid=0");
    const LibC = struct {
        extern "c" fn getpgrp() c_int;
    };
    const pid = std.c.getpid();
    const pgid = LibC.getpgrp();
    return std.fmt.allocPrint(alloc, "pid={d} pgid={d}", .{ pid, pgid });
}
