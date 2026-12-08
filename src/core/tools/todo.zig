//! Process-local whole-list todo scratchpad. The runtime owns one State.
const std = @import("std");

pub const Output = struct {
    alloc: std.mem.Allocator,
    text: []u8,
    details_json: []u8,

    pub fn deinit(self: *Output) void {
        self.alloc.free(self.text);
        self.alloc.free(self.details_json);
        self.* = undefined;
    }
};

pub const State = struct {
    alloc: std.mem.Allocator,
    items: []Item = &.{},

    const Status = enum { pending, in_progress, completed };
    const Item = struct { content: []u8, status: Status };

    pub fn init(alloc: std.mem.Allocator) State {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *State) void {
        freeItems(self.alloc, self.items);
        self.* = undefined;
    }

    pub fn write(self: *State, raw_json: []const u8) !Output {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, raw_json, .{
            .allocate = .alloc_always,
            .duplicate_field_behavior = .@"error",
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidArguments,
        };
        defer parsed.deinit();
        return self.writeValue(parsed.value);
    }

    /// Already validated live arguments. Copy before publishing; this borrows
    /// nothing after return and uses the same atomic replacement as raw write.
    /// Content is a JS string carried as WTF-8, not reparsed through JSON.
    pub fn writeValue(self: *State, original: std.json.Value) !Output {
        // Only validated root NaN has Pi's primitive fallback here: reading
        // its .todos yields undefined, so the installed handler uses []. Other
        // primitives remain invalid; the raw/native JSON route cannot make NaN.
        const todos: std.json.Value = if (original == .object)
            original.object.get("todos") orelse return error.InvalidArguments
        else if (original == .float and std.math.isNan(original.float))
            .{ .array = std.json.Array.init(self.alloc) }
        else
            return error.InvalidArguments;
        if (todos != .array) return error.InvalidArguments;
        var next: std.ArrayListUnmanaged(Item) = .empty;
        errdefer {
            for (next.items) |item| self.alloc.free(item.content);
            next.deinit(self.alloc);
        }
        for (todos.array.items) |value| {
            if (value != .object) return error.InvalidArguments;
            const content = value.object.get("content") orelse return error.InvalidArguments;
            const status = value.object.get("status") orelse return error.InvalidArguments;
            if (content != .string or status != .string) return error.InvalidArguments;
            const parsed_status = std.meta.stringToEnum(Status, status.string) orelse return error.InvalidArguments;
            const owned = try self.alloc.dupe(u8, content.string);
            errdefer self.alloc.free(owned);
            try next.append(self.alloc, .{ .content = owned, .status = parsed_status });
        }
        const owned_items = try next.toOwnedSlice(self.alloc);
        errdefer freeItems(self.alloc, owned_items);
        // Preparing the result is part of replacement: an allocation failure
        // must not publish a list for which the caller received no result.
        const output = try render(self.alloc, owned_items, true);
        freeItems(self.alloc, self.items);
        self.items = owned_items;
        return output;
    }

    pub fn read(self: *State) !Output {
        return render(self.alloc, self.items, false);
    }

    fn freeItems(alloc: std.mem.Allocator, items: []Item) void {
        for (items) |item| alloc.free(item.content);
        alloc.free(items);
    }

    fn render(alloc: std.mem.Allocator, items: []const Item, writing: bool) !Output {
        var counts = [_]usize{ 0, 0, 0 };
        for (items) |item| counts[@backingInt(item.status)] += 1;
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(alloc);
        if (writing) {
            const summary = try std.fmt.allocPrint(alloc, "{d} todos ({d} pending, {d} in progress, {d} completed)", .{ items.len, counts[0], counts[1], counts[2] });
            defer alloc.free(summary);
            try text.appendSlice(alloc, summary);
            if (items.len != 0) try text.appendSlice(alloc, "\n\n");
        } else if (items.len == 0) {
            try text.appendSlice(alloc, "(no todos)");
        }
        for (items, 0..) |item, i| {
            if (i != 0) try text.append(alloc, '\n');
            const glyph: []const u8 = switch (item.status) {
                .pending => "[ ] ",
                .in_progress => "[~] ",
                .completed => "[x] ",
            };
            try text.appendSlice(alloc, glyph);
            try text.appendSlice(alloc, item.content);
        }
        const owned_text = try text.toOwnedSlice(alloc);
        errdefer alloc.free(owned_text);
        const details = if (writing)
            try std.fmt.allocPrint(alloc, "{{\"pending\":{d},\"in_progress\":{d},\"completed\":{d},\"total\":{d}}}", .{ counts[0], counts[1], counts[2], items.len })
        else
            try std.fmt.allocPrint(alloc, "{{\"total\":{d}}}", .{items.len});
        return .{ .alloc = alloc, .text = owned_text, .details_json = details };
    }
};

test "todo whole-list output retains exact permissive source semantics" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    var output = try state.write(
        \\{"todos":[{"content":"","status":"pending"},{"content":"First","status":"in_progress"},{"content":"Second","status":"in_progress"},{"content":"Done","status":"completed"}]}
    );
    defer output.deinit();
    const actual = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}", .{ output.text, output.details_json });
    defer std.testing.allocator.free(actual);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "4 todos (1 pending, 2 in progress, 1 completed)
        \\
        \\[ ] 
        \\[~] First
        \\[~] Second
        \\[x] Done
        \\{"pending":1,"in_progress":2,"completed":1,"total":4}"
    ).expectEqual(actual);
}

test "todo bad replacement retains previous list and new state starts empty" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    var written = try state.write("{\"todos\":[{\"content\":\"Keep\",\"status\":\"pending\"}]}");
    defer written.deinit();
    const invalid = [_][]const u8{
        "{}",                                                    "null",                                                                             "{\"todos\":null}", "{\"todos\":[{\"content\":42,\"status\":\"pending\"}]}",
        "{\"todos\":[{\"content\":\"x\",\"status\":\"done\"}]}", "{\"todos\":[{\"content\":\"x\",\"status\":\"completed\"},{\"content\":\"bad\"}]}",
    };
    for (invalid) |raw| try std.testing.expectError(error.InvalidArguments, state.write(raw));
    var read = try state.read();
    defer read.deinit();
    var fresh = State.init(std.testing.allocator);
    defer fresh.deinit();
    var empty = try fresh.read();
    defer empty.deinit();
    const actual = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n{s}\n{s}", .{ read.text, read.details_json, empty.text, empty.details_json });
    defer std.testing.allocator.free(actual);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "[ ] Keep
        \\{"total":1}
        \\(no todos)
        \\{"total":0}"
    ).expectEqual(actual);
}

test "todo empty replacement clears process state" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();
    var output = try state.write("{\"todos\":[]}");
    defer output.deinit();
    const actual = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}", .{ output.text, output.details_json });
    defer std.testing.allocator.free(actual);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "0 todos (0 pending, 0 in progress, 0 completed)
        \\{"pending":0,"in_progress":0,"completed":0,"total":0}"
    ).expectEqual(actual);
}

test "todo all allocation failure paths free candidate lists and outputs" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var state = State.init(alloc);
            defer state.deinit();
            var first = try state.write("{\"todos\":[{\"content\":\"first\",\"status\":\"pending\"}]}");
            defer first.deinit();
            var second = try state.write("{\"todos\":[{\"content\":\"next\",\"status\":\"completed\"},{\"content\":\"\",\"status\":\"in_progress\"}]}");
            defer second.deinit();
            var read = try state.read();
            defer read.deinit();
        }
    }.run, .{});
}

test "todo allocation failure never publishes an unreturned replacement" {
    const alloc = std.testing.allocator;
    var succeeded = false;
    for (0..128) |fail_index| {
        var state = State.init(alloc);
        defer state.deinit();
        var first = try state.write("{\"todos\":[{\"content\":\"keep\",\"status\":\"pending\"}]}");
        first.deinit();
        const previous = state.items.ptr;
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        state.alloc = failing.allocator();
        var output = state.write("{\"todos\":[{\"content\":\"replacement\",\"status\":\"completed\"}]}") catch |err| {
            state.alloc = alloc;
            if (err != error.OutOfMemory) return err;
            try std.testing.expect(state.items.ptr == previous);
            var read = try state.read();
            defer read.deinit();
            try std.testing.expectEqualStrings("[ ] keep", read.text);
            continue;
        };
        defer output.deinit();
        state.alloc = alloc;
        succeeded = true;
        break;
    }
    try std.testing.expect(succeeded);
}

test "todo installed source write and read fixtures" {
    const alloc = std.testing.allocator;
    const fixtures = try std.json.parseFromSlice(std.json.Value, alloc, @embedFile("patch/reference.json"), .{});
    defer fixtures.deinit();
    var state = State.init(alloc);
    defer state.deinit();
    for (fixtures.value.object.get("todoCases").?.array.items) |fixture| {
        const raw = try std.json.Stringify.valueAlloc(alloc, fixture.object.get("input").?, .{});
        defer alloc.free(raw);
        var output = try state.write(raw);
        defer output.deinit();
        var read = try state.read();
        defer read.deinit();
        const expected_write = fixture.object.get("write").?.object;
        const expected_read = fixture.object.get("read").?.object;
        try std.testing.expectEqualStrings(expected_write.get("content").?.array.items[0].object.get("text").?.string, output.text);
        try std.testing.expectEqualStrings(expected_read.get("content").?.array.items[0].object.get("text").?.string, read.text);
        const write_details = try std.json.Stringify.valueAlloc(alloc, expected_write.get("details").?, .{});
        defer alloc.free(write_details);
        const read_details = try std.json.Stringify.valueAlloc(alloc, expected_read.get("details").?, .{});
        defer alloc.free(read_details);
        try std.testing.expectEqualStrings(write_details, output.details_json);
        try std.testing.expectEqualStrings(read_details, read.details_json);
    }
}

test "todo fuzz validates arbitrary JSON without partial replacement" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var state = State.init(std.testing.allocator);
            defer state.deinit();
            var first = try state.write("{\"todos\":[{\"content\":\"keep\",\"status\":\"pending\"}]}");
            first.deinit();
            var output = state.write(smith.in orelse "") catch |err| switch (err) {
                error.InvalidArguments => {
                    var read = try state.read();
                    defer read.deinit();
                    try std.testing.expectEqualStrings("[ ] keep", read.text);
                    return;
                },
                else => return err,
            };
            defer output.deinit();
        }
    }.run, .{ .corpus = &.{ "", "{}", "{\"todos\":[]}", "{\"todos\":[{\"content\":\"x\",\"status\":\"in_progress\"}]}", "{\"todos\":[{\"content\":42,\"status\":\"pending\"}]}" } });
}
