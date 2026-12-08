//! The Pi 0.85.1 built-in tool definitions, generated from
//! `request-diff-r1/oracle/tools_reference.json` (tools_oracle.mjs run against the
//! installed `dist/core/tools/index.js`). Do not edit by hand: the replay test in
//! `pi_tools_test.zig` compares every field with the oracle.
//!
//! `parameters` is `JSON.stringify` of the TypeBox schema, key order as Pi emits it
//! (`type`, `required`, `properties`). `supported` says whether pz has an executor whose
//! arguments map exactly onto the definition; the others are refused in Pi mode.
//!
//! `output_schema_json` is the one field the 0.85.1 oracle does not have: Pi 1.4.0 added
//! `outputSchema` to every tool definition (`tool-definition-wrapper.js`), and `bash` and
//! `read` declare one. It stays null where Pi declares none, so the replay test comparing
//! the other fields with `pi_tools_reference.json` is unaffected.

pub const Def = struct {
    name: []const u8,
    description: []const u8,
    parameters: []const u8,
    /// Pi 1.4.0's `outputSchema`: the declared shape of the tool's `structuredContent`.
    /// Null means the tool declares none (Pi leaves the field `undefined`).
    output_schema_json: ?[]const u8 = null,
    /// Pi 1.4.0's `constrainedSampling` (`tool-definition-wrapper.js:9` copies the
    /// definition's field onto the published tool). `read`, `bash`, `powershell`, `edit`
    /// and `write` carry `{type:"json_schema", strict:"prefer"}`; `grep`, `find` and `ls`
    /// carry none.
    constrained_sampling: @import("../providers/constrained_sampling.zig").Sampling = .none,
    snippet: ?[]const u8,
    guidelines: []const []const u8,
    supported: bool,
};

/// Pi 1.4.0 `bash.js:40-48`, `JSON.stringify` of `bashOutputSchema`:
///
/// ```js
/// const bashOutputSchema = Type.Object({
///     output: Type.String({ description: "Combined stdout and stderr, possibly truncated" }),
///     truncated: Type.Boolean(),
///     full_output_path: Type.Optional(Type.String({ description: "Full output, when truncated" })),
///     exit_code: Type.Number(),
///     wall_time_seconds: Type.Number(),
/// });
/// ```
///
/// TypeBox's order (`type`, `required`, `properties`), with the one `Type.Optional` key left out of
/// `required` — the same convention as every `parameters` row. `powershell` shares it: Pi's
/// `powershell.js` builds its definition with `createShellToolDefinition` from `bash.js`.
const shell_output_schema =
    \\{"type":"object","required":["output","truncated","exit_code","wall_time_seconds"],"properties":{"output":{"type":"string","description":"Combined stdout and stderr, possibly truncated"},"truncated":{"type":"boolean"},"full_output_path":{"type":"string","description":"Full output, when truncated"},"exit_code":{"type":"number"},"wall_time_seconds":{"type":"number"}}}
;

/// Pi 1.4.0 `read.js:25-28` (`readOutputSchema`), `JSON.stringify` of the
/// TypeBox schema: the text of a file, or the image block of a picture with
/// the text that goes with it.
///
/// ```js
/// const readOutputSchema = Type.Union([
///     Type.String(),
///     Type.Object({
///         type: Type.Literal("image"),
///         data: Type.String(),
///         mimeType: Type.String(),
///         note: Type.String(),
///     }),
/// ]);
/// ```
const read_output_schema =
    \\{"anyOf":[{"type":"string"},{"type":"object","required":["type","data","mimeType","note"],"properties":{"type":{"type":"string","const":"image"},"data":{"type":"string"},"mimeType":{"type":"string"},"note":{"type":"string"}}}]}
;

/// Pi's registry order (`createAllToolDefinitions`).
pub const all = [_]Def{
    .{
        .name = "read",
        .constrained_sampling = .json_schema_prefer,
        .description =
            \\Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.
            ,
        .parameters =
            \\{"type":"object","required":["path"],"properties":{"path":{"type":"string","description":"Path to the file to read (relative or absolute)"},"offset":{"type":"number","description":"Line number to start reading from (1-indexed)"},"limit":{"type":"number","description":"Maximum number of lines to read"}}}
            ,
        .output_schema_json = read_output_schema,
        .snippet =
            \\Read file contents
            ,
        .guidelines = &.{
            \\Use read to examine files instead of cat or sed.
            ,
        },
        .supported = true,
    },
    .{
        .name = "bash",
        .constrained_sampling = .json_schema_prefer,
        .description =
            \\Execute a bash command in the current working directory. Returns stdout and stderr. Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.
            ,
        .parameters =
            \\{"type":"object","required":["command"],"properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout":{"type":"number","description":"Timeout in seconds (optional, no default timeout)"}}}
            ,
        .output_schema_json = shell_output_schema,
        .snippet =
            \\Execute bash commands (ls, grep, find, etc.)
            ,
        .guidelines = &.{
            \\You can inspect PI_* environment variables for current model and session details.
            ,
        },
        .supported = true,
    },
    .{
        .name = "powershell",
        .constrained_sampling = .json_schema_prefer,
        .description =
            \\Execute a PowerShell command in the current working directory. Returns stdout and stderr. Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.
            ,
        .parameters =
            \\{"type":"object","required":["command"],"properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout":{"type":"number","description":"Timeout in seconds (optional, no default timeout)"}}}
            ,
        .output_schema_json = shell_output_schema,
        .snippet =
            \\Execute PowerShell commands
            ,
        .guidelines = &.{
            \\You can inspect PI_* environment variables for current model and session details.
            ,
        },
        .supported = true,
    },
    .{
        .name = "edit",
        .constrained_sampling = .json_schema_prefer,
        .description =
            \\Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes.
            ,
        .parameters =
            \\{"type":"object","required":["path","edits"],"properties":{"path":{"type":"string","description":"Path to the file to edit (relative or absolute)"},"edits":{"type":"array","items":{"type":"object","required":["oldText","newText"],"properties":{"oldText":{"type":"string","description":"Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call."},"newText":{"type":"string","description":"Replacement text for this targeted edit."}}},"description":"One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead."}}}
            ,
        .snippet =
            \\Make precise file edits with exact text replacement, including multiple disjoint edits in one call
            ,
        .guidelines = &.{
            \\Use edit for precise changes (edits[].oldText must match exactly)
            ,
            \\When changing multiple separate locations in one file, use one edit call with multiple entries in edits[] instead of multiple edit calls
            ,
            \\Each edits[].oldText is matched against the original file, not after earlier edits are applied. Do not emit overlapping or nested edits. Merge nearby changes into one edit.
            ,
            \\Keep edits[].oldText as small as possible while still being unique in the file. Do not pad with large unchanged regions.
            ,
        },
        .supported = true,
    },
    .{
        .name = "write",
        .constrained_sampling = .json_schema_prefer,
        .description =
            \\Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories.
            ,
        .parameters =
            \\{"type":"object","required":["path","content"],"properties":{"path":{"type":"string","description":"Path to the file to write (relative or absolute)"},"content":{"type":"string","description":"Content to write to the file"}}}
            ,
        .snippet =
            \\Create or overwrite files
            ,
        .guidelines = &.{
            \\Use write only for new files or complete rewrites.
            ,
        },
        .supported = true,
    },
    .{
        .name = "grep",
        .description =
            \\Search file contents for a pattern. Returns matching lines with file paths and line numbers. Respects .gitignore. Output is truncated to 100 matches or 50KB (whichever is hit first). Long lines are truncated to 500 chars.
            ,
        .parameters =
            \\{"type":"object","required":["pattern"],"properties":{"pattern":{"type":"string","description":"Search pattern (regex or literal string)"},"path":{"type":"string","description":"Directory or file to search (default: current directory)"},"glob":{"type":"string","description":"Filter files by glob pattern, e.g. '*.ts' or '**/*.spec.ts'"},"ignoreCase":{"type":"boolean","description":"Case-insensitive search (default: false)"},"literal":{"type":"boolean","description":"Treat pattern as literal string instead of regex (default: false)"},"context":{"type":"number","description":"Number of lines to show before and after each match (default: 0)"},"limit":{"type":"number","description":"Maximum number of matches to return (default: 100)"}}}
            ,
        .snippet =
            \\Search file contents for patterns (respects .gitignore)
            ,
        .guidelines = &.{},
        .supported = true,
    },
    .{
        .name = "find",
        .description =
            \\Search for files by glob pattern. Returns matching file paths relative to the search directory. Respects .gitignore. Output is truncated to 1000 results or 50KB (whichever is hit first).
            ,
        .parameters =
            \\{"type":"object","required":["pattern"],"properties":{"pattern":{"type":"string","description":"Glob pattern to match files, e.g. '*.ts', '**/*.json', or 'src/**/*.spec.ts'"},"path":{"type":"string","description":"Directory to search in (default: current directory)"},"limit":{"type":"number","description":"Maximum number of results (default: 1000)"}}}
            ,
        .snippet =
            \\Find files by glob pattern (respects .gitignore)
            ,
        .guidelines = &.{},
        .supported = true,
    },
    .{
        .name = "ls",
        .description =
            \\List directory contents. Returns entries sorted alphabetically, with '/' suffix for directories. Includes dotfiles. Output is truncated to 500 entries or 50KB (whichever is hit first).
            ,
        .parameters =
            \\{"type":"object","properties":{"path":{"type":"string","description":"Directory to list (default: current directory)"},"limit":{"type":"number","description":"Maximum number of entries to return (default: 500)"}}}
            ,
        .snippet =
            \\List directory contents
            ,
        .guidelines = &.{},
        .supported = true,
    },
};
