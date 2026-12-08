#!/usr/bin/env python3
"""Prove the RED half of the audit fixes: revert one fix at a time, run its
test, and show that the test fails without the fix.

The script restores every file it touches, so the worktree ends as it started.
"""
import os
import shutil
import subprocess

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
BACKUP = os.path.join(ROOT, ".tmp", "red-backup")

FILES = [
    "src/app/args.zig",
    "src/app/cli.zig",
    "src/app/report.zig",
    "src/app/runtime.zig",
    "src/app.zig",
]

# (name, test filter, file, [(old, new), ...])
REVERSALS = [
    (
        "CLI-03 @file is a prompt",
        "CLI-03",
        "src/app/args.zig",
        [("and out.post_arg_count == 0 and out.file_arg_count == 0)", "and out.post_arg_count == 0)")],
    ),
    (
        "CLI-04 the unknown option is named",
        "CLI-04",
        "src/app/args.zig",
        [("        if (detail) |d| d.unknown_arg = tok;\n        return error.UnknownArg;", "        return error.UnknownArg;")],
    ),
    (
        "CLI-05 a missing value names its flag",
        "CLI-05",
        "src/app/report.zig",
        [
            (
                '    .{ "MissingModelValue", Rule{\n        .summary = "missing value for --model",\n        .next = "pass a model id after the flag, for example --model provider/id",\n    } },',
                "",
            ),
            (
                '    if (std.mem.startsWith(u8, name, "Missing") and std.mem.endsWith(u8, name, "Value")) {\n        return .{\n            .summary = "a flag was given without the value it needs",\n            .next = "pass the value after the flag; run pz --help for the flags that take one",\n        };\n    }\n',
                "",
            ),
        ],
    ),
    (
        "CLI-01 the profile names the model",
        "CLI-01",
        "src/app/runtime.zig",
        [(
            "    if (run_cmd.model_set) {\n        return pi_model_choice.choose(reg, run_cmd.cfg.model, provider);\n    }",
            "    if (run_cmd.model_set) {\n        return .{ .model = .{ .provider = run_cmd.cfg.provider, .id = run_cmd.cfg.model } };\n    }",
        )],
    ),
    (
        "CLI-10 the rpc prompt takes pi's message",
        "CLI-10",
        "src/app/runtime.zig",
        [(
            'const prompt = req.text orelse req.message orelse req.arg orelse "";',
            'const prompt = req.text orelse req.arg orelse "";',
        )],
    ),
    (
        "CLI-13 the missing @file is named",
        "CLI-13",
        "src/app/cli.zig",
        [
            (
                '''    // pi reads an `@file` into the message, and names the path when the file
    // is not there (`cli/file-processor.js`).
    if (try missingFileArg(alloc, dir, parsed.fileArgSlice())) |path| {
        defer alloc.free(path);
        const msg = try fileNotFoundMsg(alloc, path);
        defer alloc.free(msg);
        iog.stderrWrite(msg) catch exitWithIoError("error: pz could not write the error\\n");
        std.process.exit(1);
    }

''',
                "",
            ),
            (
                '''/// The message pi prints for an `@file` argument that names nothing:
/// `Error: File not found: <path>`.
pub fn fileNotFoundMsg(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Error: File not found: {s}\\n", .{path});
}

/// The absolute path of the first `@file` argument that names no file.
///
/// The paths are resolved against the working directory, the way pi resolves
/// them (`cli/file-processor.js`).
fn missingFileArg(alloc: std.mem.Allocator, dir: std.Io.Dir, files: []const []const u8) !?[]u8 {
    for (files) |path| {
        const stat = dir.statFile(iog.get(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                const cwd = try iog.realpathAlloc(alloc, dir, ".");
                defer alloc.free(cwd);
                return try std.fs.path.resolve(alloc, &.{ cwd, path });
            },
            else => continue,
        };
        _ = stat;
    }
    return null;
}

''',
                "",
            ),
        ],
    ),
]


def run_tests(filter_text):
    # The build runs itself: the helper script is not part of the repository.
    env = dict(os.environ)
    env["PATH"] = "/home/user/tools/zig-x86_64-linux-0.17.0:" + env.get("PATH", "")
    env["ZIG_GLOBAL_CACHE_DIR"] = "/home/user/zig-gcache"
    result = subprocess.run(
        [
            "flock", "/tmp/pz-lock2", "nice", "-n", "10", "timeout", "1800",
            "zig", "build", "test", "-Dgit-hash=dev", "-Dtest-filter=" + filter_text,
            "-j4", "--summary", "all",
        ],
        cwd=ROOT, capture_output=True, text=True, timeout=1800, env=env,
    )
    return result.returncode, result.stdout + result.stderr


def main():
    os.makedirs(BACKUP, exist_ok=True)
    for rel in FILES:
        shutil.copy2(os.path.join(ROOT, rel), os.path.join(BACKUP, os.path.basename(rel)))
    try:
        for name, filt, rel, edits in REVERSALS:
            path = os.path.join(ROOT, rel)
            with open(path, encoding="utf-8") as handle:
                text = handle.read()
            missing = False
            for old, new in edits:
                if old not in text:
                    print("SKIP %s: the reversal text is not in %s" % (name, rel))
                    missing = True
                    break
                text = text.replace(old, new, 1)
            if missing:
                continue
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(text)
            code, out = run_tests(filt)
            failed = code != 0
            print("%-45s %s (exit %s)" % (name, "RED (test failed)" if failed else "GREEN (test passed!)", code))
            if not failed:
                print(out[-3000:])
            shutil.copy2(os.path.join(BACKUP, os.path.basename(rel)), path)
    finally:
        for rel in FILES:
            shutil.copy2(os.path.join(BACKUP, os.path.basename(rel)), os.path.join(ROOT, rel))
    print("restored")


if __name__ == "__main__":
    main()
