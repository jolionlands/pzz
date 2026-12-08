//! P-03: `read` declares Pi's output schema, and a picture is scaled into the model's box.
//!
//! Pi 1.4.0 `read.js:25-28` declares the union schema of a `read` result (`string`, or the
//! image block of a picture), and `read.js:87-90` hands the model's `inputLimits.images.resize`
//! to the resizer. pz publishes the schema on the definition, and scales a picture into the
//! model's box instead of refusing it at 2000x2000.
//!
//! The two pictures are PNG files written by another tool (python's zlib), so the test does not
//! measure pz's own PNG writer against itself.
const std = @import("std");
const iog = @import("iog");
const builtin_tools = @import("builtin.zig");
const loop = @import("../loop.zig");
const path_guard = @import("path_guard.zig");
const image_decode = @import("../image_decode.zig");
const models_json = @import("../providers/models_json.zig");

const Allocator = std.mem.Allocator;

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

fn opts(a: Allocator, reg: @import("../tools.zig").Registry, mode: *Mode, cwd: []const u8) loop.Opts {
    return .{
        .alloc = a,
        .sid = "p03-session",
        .pi_turns = true,
        .cwd = cwd,
        .prompt = "test",
        .model = "p03-model",
        .provider_label = "p03-provider",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    };
}

/// A picture of 32 by 16 pixels.
const small_png =
    "iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAYAAAB3AH1ZAAACUklEQVR42hXOkQKdAAAAwAeDIAiCIAiCIAiCIAiCIAiCIAiC" ++
    "IAiCINifbxec3+/3+/vvDwEhETEJKRk5BSUVNQ0tHT0DIxMzCysbOwcnFzcPL79fIEBASERMQkpGTkFJRU1DS0fPwMjEzMLK" ++
    "xs7BycXNwxt8gUiAgJCImISUjJyCkoqahpaOnoGRiZmFlY2dg5OLm4c3+gKJAAEhETEJKRk5BSUVNQ0tHT0DIxMzCysbOwcn" ++
    "FzcPb/IFMgECQiJiElIycgpKKmoaWjp6BkYmZhZWNnYOTi5uHt7sCxQCBIRExCSkZOQUlFTUNLR09AyMTMwsrGzsHJxc3Dy8" ++
    "xReoBAgIiYhJSMnIKSipqGlo6egZGJmYWVjZ2Dk4ubh5eKsv0AgQEBIRk5CSkVNQUlHT0NLRMzAyMbOwsrFzcHJx8/A2X6AT" ++
    "ICAkIiYhJSOnoKSipqGlo2dgZGJmYWVj5+Dk4ubh7b7AIEBASERMQkpGTkFJRU1DS0fPwMjEzMLKxs7BycXNwzt8gUmAgJCI" ++
    "mISUjJyCkoqahpaOnoGRiZmFlY2dg5OLm4d3+gKLAAEhETEJKRk5BSUVNQ0tHT0DIxMzCysbOwcnFzcP7/IFNgECQiJiElIy" ++
    "cgpKKmoaWjp6BkYmZhZWNnYOTi5uHt7tCxwCBIRExCSkZOQUlFTUNLR09AyMTMwsrGzsHJxc3Dy8xxe4BAgIiYhJSMnIKSip" ++
    "qGlo6egZGJmYWVjZ2Dk4ubh5eK8v8AgQEBIRk5CSkVNQUlHT0NLRMzAyMbOwsrFzcHJx8/DyH/jR8i5hA/7qAAAAAElFTkSu" ++
    "QmCC";

/// A picture of 2048 by 8 pixels: over Pi's own 2000 pixel default.
const wide_png =
    "iVBORw0KGgoAAAANSUhEUgAACAAAAAAICAYAAABtGx86AAAEGUlEQVR42u3QEVczDACG4cEHg8EgGASDwSAYBINgEAyCQTAI" ++
    "gkEwCIIgGAwGg0EwCIJgMAiCIAiCIBgMBkEwCIJBEOyc97t+x84D1w+470KhMPj3H0VKlNmjwj5VatQ5oMEhTY5ocUybEzqc" ++
    "0uWMc3pc0OeSK665YcCQEWMm3DLljnsemDHnkSeeeeGVN975YMGSFZ98seabHzb88seW9Kc//elPf/rTn/70pz/96U9/+tOf" ++
    "/vSnP/3pT3/605/+9Kc//elPf/p3o79oAEVKlNmjwj5VatQ5oMEhTY5ocUybEzqc0uWMc3pc0OeSK665YcCQEWMm3DLljnse" ++
    "mDHnkSeeeeGVN975YMGSFZ98seabHzb88seW9Kc//elPf/rTn/70pz/96U9/+tOf/vSnP/3pT3/605/+9Kc//elPf/p3or9Q" ++
    "NoAiJcrsUWGfKjXqHNDgkCZHtDimzQkdTulyxjk9LuhzyRXX3DBgyIgxE26Zcsc9D8yY88gTz7zwyhvvfLBgyYpPvljzzQ8b" ++
    "fvljS/rTn/70pz/96U9/+tOf/vSnP/3pT3/605/+9Kc//elPf/rTn/70pz/9O9FfqBhAkRJl9qiwT5UadQ5ocEiTI1oc0+aE" ++
    "Dqd0OeOcHhf0ueSKa24YMGTEmAm3TLnjngdmzHnkiWdeeOWNdz5YsGTFJ1+s+eaHDb/8sSX96U9/+tOf/vSnP/3pT3/605/+" ++
    "9Kc//elPf/rTn/70pz/96U9/+tOf/p3oL1QNoEiJMntU2KdKjToHNDikyREtjmlzQodTupxxTo8L+lxyxTU3DBgyYsyEW6bc" ++
    "cc8DM+Y88sQzL7zyxjsfLFiy4pMv1nzzw4Zf/tiS/vSnP/3pT3/605/+9Kc//elPf/rTn/70pz/96U9/+tOf/vSnP/3pT/9O" ++
    "9BfqBlCkRJk9KuxTpUadAxoc0uSIFse0OaHDKV3OOKfHBX0uueKaGwYMGTFmwi1T7rjngRlzHnnimRdeeeOdDxYsWfHJF2u+" ++
    "+WHDL39sSX/605/+9Kc//elPf/rTn/70pz/96U9/+tOf/vSnP/3pT3/605/+9Kd/J/oLDQMoUqLMHhX2qVKjzgENDmlyRItj" ++
    "2pzQ4ZQuZ5zT44I+l1xxzQ0DhowYM+GWKXfc88CMOY888cwLr7zxzgcLlqz45Is13/yw4Zc/tqQ//elPf/rTn/70pz/96U9/" ++
    "+tOf/vSnP/3pT3/605/+9Kc//elPf/rTvxP9haYBFClRZo8K+1SpUeeABoc0OaLFMW1O6HBKlzPO6XFBn0uuuOaGAUNGjJlw" ++
    "y5Q77nlgxpxHnnjmhVfeeOeDBUtWfPLFmm9+2PDLH1vSn/70pz/96U9/+tOf/vSnP/3pT3/605/+9Kc//elPf/rTn/70pz/9" ++
    "6d+F/v8B1TBH27xpI+cAAAAASUVORK5CYII=";

/// The bytes of a base64 fixture.
fn pngBytes(alloc: Allocator, b64: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(b64));
    errdefer alloc.free(out);
    try decoder.decode(out, b64);
    return out;
}

/// The picture behind the base64 payload of an image part.
fn decodeImage(alloc: Allocator, data: []const u8) !image_decode.Image {
    const decoder = std.base64.standard.Decoder;
    const raw = try alloc.alloc(u8, try decoder.calcSizeForSlice(data));
    defer alloc.free(raw);
    try decoder.decode(raw, data);
    return image_decode.decodeBytes(alloc, raw) orelse return error.TestUnexpectedResult;
}

test "PI140-P03-read-output-schema" {
    // read.js:25-28 `const readOutputSchema = Type.Union([Type.String(), Type.Object({ type:
    // Type.Literal("image"), data: Type.String(), mimeType: Type.String(), note: Type.String() })])`,
    // published by `tool-definition-wrapper.js` as `outputSchema: definition.outputSchema`.
    const alloc = std.testing.allocator;
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = &.{ "read", "bash", "write" } } });
    defer rt.deinit();
    const reg = rt.registry();

    const read = reg.byName("read") orelse return error.TestMissingTool;
    const schema = read.spec.output_schema_json orelse return error.TestMissingOutputSchema;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, schema, .{});
    defer parsed.deinit();
    const any_of = parsed.value.object.get("anyOf") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), any_of.array.items.len);
    // The text of a file.
    try std.testing.expectEqualStrings("string", any_of.array.items[0].object.get("type").?.string);
    // The image block of a picture.
    const image = any_of.array.items[1].object;
    try std.testing.expectEqualStrings("object", image.get("type").?.string);
    const required = image.get("required").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), required.len);
    try std.testing.expectEqualStrings("type", required[0].string);
    try std.testing.expectEqualStrings("data", required[1].string);
    try std.testing.expectEqualStrings("mimeType", required[2].string);
    try std.testing.expectEqualStrings("note", required[3].string);
    const properties = image.get("properties").?.object;
    try std.testing.expectEqualStrings("image", properties.get("type").?.object.get("const").?.string);
    for ([_][]const u8{ "data", "mimeType", "note" }) |name| {
        try std.testing.expectEqualStrings("string", properties.get(name).?.object.get("type").?.string);
    }
    // A tool that declares no output schema says so: absent, not an empty schema.
    const write = reg.byName("write") orelse return error.TestMissingTool;
    try std.testing.expect(write.spec.output_schema_json == null);
}

test "PI140-P03-read-image-resize" {
    // read.js:87-90 hands `ctx.model.inputLimits.images.resize` to the resizer, and
    // `image-resize-core.js` scales the picture into that box. A model that names a box gets
    // that box, not Pi's 2000x2000 default.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "small.png", try pngBytes(a, small_png));

    var mode: Mode = .{};
    // The model's box: 8 by 8 pixels, and 4096 bytes of base64.
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{"read"}, .image_resize = .{ .max_width = 8, .max_height = 8, .max_bytes = 4096 } } });
    defer rt.deinit();
    const reg = rt.registry();
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"small.png\"}}", .{});
    const result = try loop.runTool(opts(a, reg, &mode, cwd), .{ .id = "p03", .name = "read", .args = args });
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
    // The payload fits the byte limit the model names.
    try std.testing.expect(result.images[0].data.len < 4096);
    // The picture went out in the model's box, and the model is told how it maps onto the file
    // (`formatDimensionNote`, image-resize.js).
    var image = try decodeImage(a, result.images[0].data);
    defer image.deinit(a);
    try std.testing.expectEqual(@as(u32, 8), image.width);
    try std.testing.expectEqual(@as(u32, 4), image.height);
    try std.testing.expectEqualStrings(
        "Read image file [image/png]\n[Image: original 32x16, displayed at 8x4. Multiply coordinates by 4.00 to map to original image.]",
        result.output,
    );
}

test "PI140-P03-read-image-structured-value" {
    // `toReadOutput` (read.js:33-38): an image block becomes `{type:"image", data, mimeType,
    // note}` with the text block as `note`.
    const pi_read = @import("read.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "small.png", try pngBytes(a, small_png));
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    const reader = pi_read.Handler.init(.{ .alloc = a, .max_bytes = 4096, .image_resize = .{ .max_width = 8, .max_height = 8 } });
    const res = try reader.run(.{
        .id = "p03-structured",
        .kind = .read,
        .args = .{ .read = .{ .path = "small.png" } },
        .src = .model,
        .at_ms = 0,
        .context = .{ .cwd = cwd, .session_id = "pi140", .pi = .{} },
    }, @import("../testutil/noop_sink.zig").sink());
    defer reader.deinitResult(res);
    try std.testing.expectEqual(@as(usize, 1), res.images.len);
    const structured = res.structured_json orelse return error.TestMissingStructuredContent;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, structured, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("image", object.get("type").?.string);
    try std.testing.expectEqualStrings("image/png", object.get("mimeType").?.string);
    try std.testing.expectEqualStrings(
        "Read image file [image/png]\n[Image: original 32x16, displayed at 8x4. Multiply coordinates by 4.00 to map to original image.]",
        object.get("note").?.string,
    );
}

test "PI140-P03-read-image-default-box" {
    // A model that names no box gets Pi's own (`image-resize-core.js` `DEFAULT_OPTIONS`):
    // 2000 by 2000 pixels. A picture over that edge is scaled, not refused.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "wide.png", try pngBytes(a, wide_png));

    var mode: Mode = .{};
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{"read"} } });
    defer rt.deinit();
    const reg = rt.registry();
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"wide.png\"}}", .{});
    const result = try loop.runTool(opts(a, reg, &mode, cwd), .{ .id = "p03", .name = "read", .args = args });
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    var image = try decodeImage(a, result.images[0].data);
    defer image.deinit(a);
    try std.testing.expectEqual(@as(u32, 2000), image.width);
    try std.testing.expectEqual(@as(u32, 8), image.height);
    try std.testing.expectEqualStrings(
        "Read image file [image/png]\n[Image: original 2048x8, displayed at 2000x8. Multiply coordinates by 1.02 to map to original image.]",
        result.output,
    );
}

test "PI140-P03-read-image-too-big" {
    // A box no picture fits: Pi says so in its own words (`image-process.js`).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "small.png", try pngBytes(a, small_png));

    var mode: Mode = .{};
    // 64 bytes of base64: no picture fits in it.
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{"read"}, .image_resize = .{ .max_bytes = 64 } } });
    defer rt.deinit();
    const reg = rt.registry();
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"small.png\"}}", .{});
    const result = try loop.runTool(opts(a, reg, &mode, cwd), .{ .id = "p03", .name = "read", .args = args });
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
    try std.testing.expectEqualStrings(
        "Read image file [image/png]\n[Image omitted: could not be resized below the inline image size limit.]",
        result.output,
    );
}

test "PI140-P03-model-resize-profile" {
    // models.json carries the limits of what a model takes (`model-schema.js`
    // `ModelInputLimitsSchema`): `inputLimits.images.resize` names the box a picture has to fit
    // before it enters the request, and a `modelOverrides` entry changes only what it names
    // (`mergeInputLimits`, provider-composer.js:26-42).
    var cfg = try models_json.parse(std.testing.allocator,
        \\{"providers":{"acme":{
        \\  "baseUrl":"https://api.acme.test/v1","api":"openai-completions",
        \\  "models":[{"id":"m1","inputLimits":{"images":{"resize":{"maxWidth":1568,"maxHeight":1568,"maxBytes":524288,"jpegQuality":75}}}}],
        \\  "modelOverrides":{"m1":{"inputLimits":{"images":{"resize":{"maxWidth":800}}}}}
        \\}}}
    );
    defer cfg.deinit();
    const m = cfg.findModel("acme", "m1").?;
    const resize = m.input_limits.?.images.?.resize.?;
    try std.testing.expectEqual(@as(u32, 800), resize.max_width.?);
    try std.testing.expectEqual(@as(u32, 1568), resize.max_height.?);
    try std.testing.expectEqual(@as(u32, 524288), resize.max_bytes.?);
    try std.testing.expectEqual(@as(u32, 75), resize.jpeg_quality.?);
    // A model that names no limits has none.
    var plain = try models_json.parse(std.testing.allocator,
        \\{"providers":{"acme":{"baseUrl":"https://api.acme.test/v1","api":"openai-completions","models":[{"id":"m2"}]}}}
    );
    defer plain.deinit();
    try std.testing.expect(plain.findModel("acme", "m2").?.input_limits == null);
}

test "PI140-P03-read-image-not-a-picture" {
    // A picture pz cannot read is not sent: the text says so in Pi's words
    // (`image-process.js`: "could not be resized below the inline image size limit").
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    // A PNG header without a picture behind it.
    const header = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 2, 0, 0, 0, 2, 0, 0, 0 };
    try iog.writeFile(tmp.dir, "broken.png", &header);

    var mode: Mode = .{};
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{"read"}, .image_resize = .{ .max_width = 1, .max_height = 1 } } });
    defer rt.deinit();
    const reg = rt.registry();
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"broken.png\"}}", .{});
    const result = try loop.runTool(opts(a, reg, &mode, cwd), .{ .id = "p03", .name = "read", .args = args });
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
    try std.testing.expectEqualStrings(
        "Read image file [image/png]\n[Image omitted: could not be resized below the inline image size limit.]",
        result.output,
    );
}

test "PI140-P03-read-image-other-format" {
    // A format pz has no codec for is not converted (`image-process.js` converts it to PNG);
    // the text says so in Pi's words.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    // A BMP header: 24 bits per pixel, one plane.
    const bmp = [_]u8{ 'B', 'M', 0, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, 1, 0, 24, 0 };
    try iog.writeFile(tmp.dir, "a.bmp", &bmp);

    var mode: Mode = .{};
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{"read"} } });
    defer rt.deinit();
    const reg = rt.registry();
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"a.bmp\"}}", .{});
    const result = try loop.runTool(opts(a, reg, &mode, cwd), .{ .id = "p03", .name = "read", .args = args });
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
    try std.testing.expectEqualStrings(
        "Read image file [image/bmp]\n[Image omitted: could not be converted to a supported inline image format.]",
        result.output,
    );
}
