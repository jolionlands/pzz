#!/usr/bin/env node
// The byte-exact oracle for pz's inline (Pi "regular" mode) renderer.
//
// It runs Pi 1.4.0's own `TuiMainScreen` (`pi-tui/dist/tui-main-screen.js`)
// against a fake terminal object and records, byte for byte, what Pi writes
// for every frame of every scenario. The recorded bytes are the goldens that
// IR-2's Zig tests compare pz's `MainScreen` against.
//
// The Pi sources are not in the worktree: they live on the `integ-1.4` git
// ref under `.pi-ref/1.4.0/pi-tui/dist`. This script materializes them into
// a scratch directory inside the worktree, drops the one missing dependency
// (`get-east-asian-width`, see `stubs/`) next to them, drives Pi's renderer,
// writes the goldens and removes the scratch directory again.
//
//   node tools/inline-oracle/gen.mjs           # write the goldens
//   node tools/inline-oracle/gen.mjs --check   # fail if the checked-in goldens differ
//   node tools/inline-oracle/gen.mjs --keep    # keep the scratch tree for debugging
//
// Nothing is stubbed inside Pi's renderer: the only stub is the width table
// of the missing npm package, and that table is Pi's own.
import { execFileSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, "..", "..");
const outDir = path.join(repo, "src", "modes", "tui", "testdata", "inline");
const scratchDir = path.join(repo, ".inline-oracle-tmp");

const PI_REF = process.env.PI_TUI_REF ?? "integ-1.4";
const PI_PREFIX = ".pi-ref/1.4.0/pi-tui/dist";

// ---------------------------------------------------------------------------
// Pi's own bytes
// ---------------------------------------------------------------------------

function git(args, opts = {}) {
    return execFileSync("git", args, { cwd: repo, maxBuffer: 256 * 1024 * 1024, ...opts });
}

/** Materialize `pi-tui/dist` and the `get-east-asian-width` stub into `root`. */
function materializePi(root) {
    const listing = git(["ls-tree", "-r", "--name-only", PI_REF, "--", PI_PREFIX])
        .toString("utf8")
        .split("\n")
        .filter((line) => line.length > 0);
    if (listing.length === 0) throw new Error(`no pi-tui/dist in ${PI_REF}`);

    const distDir = path.join(root, "pi-tui", "dist");
    const files = [];
    for (const entry of listing) {
        const rel = entry.slice(PI_PREFIX.length + 1);
        const dest = path.join(distDir, rel);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        const bytes = git(["show", `${PI_REF}:${entry}`]);
        fs.writeFileSync(dest, bytes);
        files.push({ path: entry, bytes: bytes.length, sha256: sha256(bytes) });
    }
    fs.writeFileSync(
        path.join(root, "pi-tui", "package.json"),
        JSON.stringify({ name: "@earendil-works/pi-tui", version: "1.4.0", type: "module" }, null, 2) + "\n",
    );

    const stubSrc = path.join(here, "stubs", "get-east-asian-width");
    const stubDest = path.join(root, "node_modules", "get-east-asian-width");
    fs.mkdirSync(stubDest, { recursive: true });
    for (const name of ["index.js", "package.json"]) {
        fs.copyFileSync(path.join(stubSrc, name), path.join(stubDest, name));
    }
    files.push({
        path: "tools/inline-oracle/stubs/get-east-asian-width/index.js",
        bytes: fs.statSync(path.join(stubSrc, "index.js")).size,
        sha256: sha256(fs.readFileSync(path.join(stubSrc, "index.js"))),
    });
    files.push({
        path: "tools/inline-oracle/stubs/get-east-asian-width/package.json",
        bytes: fs.statSync(path.join(stubSrc, "package.json")).size,
        sha256: sha256(fs.readFileSync(path.join(stubSrc, "package.json"))),
    });

    return { distDir, files };
}

function sha256(buf) {
    return crypto.createHash("sha256").update(buf).digest("hex");
}

// ---------------------------------------------------------------------------
// The fake terminal (plan Appendix A)
// ---------------------------------------------------------------------------

class FakeTerm {
    constructor(cols, rows) {
        this.columns = cols;
        this.rows = rows;
        this.out = [];
    }
    start() {}
    stop() {}
    drainInput() {}
    write(data) {
        this.out.push(data);
    }
    hideCursor() {
        this.out.push("\x1b[?25l");
    }
    showCursor() {
        this.out.push("\x1b[?25h");
    }
}

// ---------------------------------------------------------------------------
// Scenarios
// ---------------------------------------------------------------------------

const BASE_CHAT = ["chat1", "chat2", "----", "abcd", "----", "footer"];
const EDITED_CHAT = ["chat1", "chat2", "----", "abcXd", "----", "footer"];

const SCENARIOS = [
    {
        name: "first_frame",
        description: "First render of N lines: no clear, no scrollback wipe, one synchronized block.",
        cols: 20,
        rows: 5,
        steps: [{ op: "render", lines: ["a", "b", "c"] }],
    },
    {
        name: "change_last_line",
        description: "The last line changes: only that row is rewritten (ESC[2K + text).",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["a", "b", "c"] },
            { op: "render", lines: ["a", "b", "C"] },
        ],
    },
    {
        name: "append_lines",
        description:
            "Four lines appended past the height, then one more: the append path moves down with CRLF " +
            "and rewrites only the appended rows.",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["a", "b", "c"] },
            { op: "render", lines: ["a", "b", "C"] },
            { op: "render", lines: ["a", "b", "C", "d", "e", "f", "g"] },
            { op: "render", lines: ["a", "b", "C", "d", "e", "f", "g", "h"] },
        ],
    },
    {
        name: "change_in_viewport",
        description: "A line inside the viewport changes: the cursor walks up to it and rewrites one row.",
        cols: 20,
        rows: 4,
        steps: [
            { op: "render", lines: ["L0", "L1", "L2", "L3", "L4", "L5", "L6"] },
            { op: "render", lines: ["L0", "L1", "L2", "L3", "L4!", "L5", "L6"] },
        ],
    },
    {
        name: "change_above_viewport",
        description:
            "A line above the viewport changes: Pi cannot touch scrollback, so it clears the screen " +
            "(ESC[2J ESC[H ESC[3J) and replays the whole document.",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["a", "b", "C", "d", "e", "f", "g", "h"] },
            { op: "render", lines: ["a", "X", "C", "d", "e", "f", "g", "h"] },
        ],
    },
    {
        name: "shrink_content",
        description:
            "Content shrinks by two rows (deletion only): the leftover rows are blanked with ESC[2K and " +
            "the cursor walks back; no redraw.",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["a", "b", "C", "d", "e", "f", "g", "h"] },
            { op: "render", lines: ["a", "b", "C", "d", "e", "f"] },
        ],
    },
    {
        name: "shrink_below_viewport",
        description:
            "Content shrinks so far that the new last line moves above the viewport top: Pi falls back " +
            "to a full clear and replay.",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["L0", "L1", "L2", "L3", "L4", "L5", "L6", "L7", "L8", "L9"] },
            { op: "render", lines: ["L0", "L1", "L2"] },
        ],
    },
    {
        name: "width_change",
        description: "The terminal width changes: Pi clears screen and scrollback and replays every line.",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["a", "b", "c"] },
            { op: "resize", cols: 30, rows: 5 },
        ],
    },
    {
        name: "height_change",
        description: "The terminal height changes: Pi clears screen and scrollback and replays every line.",
        cols: 20,
        rows: 6,
        steps: [
            { op: "render", lines: BASE_CHAT },
            { op: "resize", cols: 20, rows: 8 },
        ],
    },
    {
        name: "long_lines",
        description:
            "A line wider than the terminal: Pi renders it on the first frame, but throws when the " +
            "differential path rewrites it (the crash path stops the screen first).",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["a", "this line is much longer than twenty columns", "c"] },
            { op: "render", lines: ["a", "this line is much longer than twenty columns!", "c"] },
        ],
    },
    {
        name: "cursor_placement",
        description:
            "The editor line carries the cursor marker: the first frame places the hardware cursor " +
            "(ESC[2A ESC[3G) and typing a character rewrites only that row.",
        cols: 20,
        rows: 6,
        steps: [
            { op: "render", lines: BASE_CHAT, cursor: { row: 3, col: 2 } },
            { op: "render", lines: EDITED_CHAT, cursor: { row: 3, col: 2 } },
        ],
    },
    {
        name: "stop_exit",
        description: "stop() leaves the frame in the scrollback: a space, a cursor-down, CRLF and the cursor back.",
        cols: 20,
        rows: 6,
        steps: [
            { op: "render", lines: ["L0", "L1", "L2", "L3", "L4", "L5", "L6"], cursor: { row: 4, col: 0 } },
            { op: "stop" },
        ],
    },
    {
        name: "sync_markers",
        description:
            "Every written frame is wrapped in ESC[?2026h / ESC[?2026l; a frame that changes nothing " +
            "writes only the cursor placement and is not wrapped.",
        cols: 20,
        rows: 6,
        steps: [
            { op: "render", lines: BASE_CHAT, cursor: { row: 3, col: 2 } },
            { op: "render", lines: BASE_CHAT, cursor: { row: 3, col: 2 } },
            { op: "render", lines: EDITED_CHAT, cursor: { row: 3, col: 2 } },
        ],
    },
    {
        name: "streaming_20_frames",
        description: "A streaming answer: twenty incremental frames, each one appending a single line.",
        cols: 20,
        rows: 6,
        steps: Array.from({ length: 20 }, (_, i) => ({
            op: "render",
            lines: Array.from({ length: i + 1 }, (_, j) => `line ${j}`),
        })),
    },
    {
        name: "force_redraw",
        description: "A forced redraw resets the render state, so the next frame counts as a width change: full replay.",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: ["a", "b", "c"] },
            { op: "force" },
        ],
    },
    {
        name: "empty_document",
        description: "An empty document renders nothing; the first non-empty frame after it is written without a clear.",
        cols: 20,
        rows: 5,
        steps: [
            { op: "render", lines: [] },
            { op: "render", lines: ["a", "b", "c"] },
        ],
    },
    {
        name: "menu_grow_close",
        description:
            "The slash menu opens (two rows appended) and closes again: the growth uses the append path, " +
            "the closing uses the deletion path.",
        cols: 20,
        rows: 6,
        steps: [
            { op: "render", lines: BASE_CHAT, cursor: { row: 3, col: 2 } },
            { op: "render", lines: [...BASE_CHAT, "menu1", "menu2"], cursor: { row: 3, col: 2 } },
            { op: "render", lines: BASE_CHAT, cursor: { row: 3, col: 2 } },
        ],
    },
    {
        name: "insert_above_editor",
        description: "A chat line is inserted above the editor: the editor row moves down and every row below it is rewritten.",
        cols: 20,
        rows: 6,
        steps: [
            { op: "render", lines: EDITED_CHAT, cursor: { row: 3, col: 2 } },
            {
                op: "render",
                lines: ["chat1", "chat2", "chat3", "----", "abcXd", "----", "footer"],
                cursor: { row: 4, col: 2 },
            },
        ],
    },
    {
        name: "show_hardware_cursor",
        description: "With the hardware cursor shown, an unchanged frame writes ESC[3G and shows the cursor.",
        cols: 20,
        rows: 6,
        steps: [
            { op: "render", lines: BASE_CHAT, cursor: { row: 3, col: 2 } },
            { op: "hardware_cursor" },
        ],
    },
];

// ---------------------------------------------------------------------------
// The run
// ---------------------------------------------------------------------------

function markCursor(lines, cursor, cursorMarker) {
    if (!cursor) return lines.slice();
    const marked = lines.slice();
    const row = marked[cursor.row];
    if (row === undefined) throw new Error(`cursor row ${cursor.row} outside the document`);
    marked[cursor.row] = row.slice(0, cursor.col) + cursorMarker + row.slice(cursor.col);
    return marked;
}

async function runScenario(tuiModule, scenario, logDir) {
    const { TuiMainScreen } = tuiModule;
    const { CURSOR_MARKER } = tuiModule.tui;

    const term = new FakeTerm(scenario.cols, scenario.rows);
    const tui = new TuiMainScreen(term, scenario.show_hardware_cursor ?? false, logDir);
    let rawLines = [];
    let cursor = null;
    let lines = [];
    // Bypass the component tree: feed the lines directly.
    tui.render = () => lines;
    // The harness drives the renderer by hand; Pi's own scheduling must not fire.
    tui.requestRender = () => {};
    tui.requestImmediateRender = () => {};

    const steps = [];
    for (const step of scenario.steps) {
        term.out = [];
        let error = null;
        try {
            switch (step.op) {
                case "render":
                    rawLines = step.lines.slice();
                    cursor = step.cursor ?? null;
                    lines = markCursor(rawLines, cursor, CURSOR_MARKER);
                    tui.doRender();
                    break;
                case "resize":
                    term.columns = step.cols;
                    term.rows = step.rows;
                    tui.doRender();
                    break;
                case "force":
                    tui.renderNow(true);
                    break;
                case "hardware_cursor":
                    tui.setShowHardwareCursor(true);
                    tui.doRender();
                    break;
                case "stop":
                    tui.stop();
                    break;
                default:
                    throw new Error(`unknown step op ${step.op}`);
            }
        } catch (err) {
            error = String(err.message).split(logDir).join("<logdir>");
        }
        steps.push({
            op: step.op,
            cols: term.columns,
            rows: term.rows,
            lines: rawLines.slice(),
            cursor: cursor ? { row: cursor.row, col: cursor.col } : null,
            show_hardware_cursor: tui.getShowHardwareCursor(),
            full_redraws: tui.fullRedraws,
            out: term.out.join(""),
            ...(error === null ? {} : { error }),
        });
    }

    return {
        scenario: scenario.name,
        description: scenario.description,
        pi_version: "1.4.0",
        cols: scenario.cols,
        rows: scenario.rows,
        show_hardware_cursor: scenario.show_hardware_cursor ?? false,
        full_redraws: tui.fullRedraws,
        steps,
    };
}

function formatGolden(golden) {
    return JSON.stringify(golden, null, 2) + "\n";
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

const args = new Set(process.argv.slice(2));
const check = args.has("--check");
const keep = args.has("--keep");

fs.mkdirSync(scratchDir, { recursive: true });
let goldens;
let provenance;
try {
    const { distDir, files } = materializePi(scratchDir);
    const logDir = path.join(scratchDir, "log");
    fs.mkdirSync(logDir, { recursive: true });

    const tuiMainScreen = await import(pathToFileURL(path.join(distDir, "tui-main-screen.js")).href);
    const tui = await import(pathToFileURL(path.join(distDir, "tui.js")).href);
    const tuiModule = { ...tuiMainScreen, tui };

    goldens = [];
    for (const scenario of SCENARIOS) {
        goldens.push(await runScenario(tuiModule, scenario, logDir));
    }

    const refCommit = git(["rev-parse", PI_REF]).toString("utf8").trim();
    provenance = {
        pi_version: "1.4.0",
        pi_source: {
            git_ref: PI_REF,
            git_commit: refCommit,
            package: "@earendil-works/pi-tui",
            path: PI_PREFIX,
        },
        stub: {
            package: "get-east-asian-width",
            reason: "the only dependency of pi-tui that the ref does not ship",
            note: "the range tables are the ones Pi 1.4.0 ships in pi-coding-agent/dist/bundle/chunks/chunk-T726RZZU.js",
        },
        generator: {
            path: "tools/inline-oracle/gen.mjs",
            sha256: sha256(fs.readFileSync(path.join(here, "gen.mjs"))),
        },
        pi_files: files.sort((a, b) => (a.path < b.path ? -1 : 1)),
        goldens: [],
    };
    for (const golden of goldens) {
        const name = `${golden.scenario}.json`;
        const text = formatGolden(golden);
        provenance.goldens.push({ file: name, bytes: Buffer.byteLength(text), sha256: sha256(text) });
    }
} finally {
    if (!keep) fs.rmSync(scratchDir, { recursive: true, force: true });
}

if (check) {
    let bad = 0;
    const expected = new Set(goldens.map((g) => `${g.scenario}.json`));
    for (const golden of goldens) {
        const name = `${golden.scenario}.json`;
        const file = path.join(outDir, name);
        if (!fs.existsSync(file)) {
            console.error(`missing ${file}`);
            bad++;
            continue;
        }
        const want = formatGolden(golden);
        const got = fs.readFileSync(file, "utf8");
        if (want !== got) {
            console.error(`differs ${file}`);
            bad++;
        }
    }
    const provenanceFile = path.join(outDir, "PROVENANCE.json");
    if (!fs.existsSync(provenanceFile)) {
        console.error(`missing ${provenanceFile}`);
        bad++;
    } else if (fs.readFileSync(provenanceFile, "utf8") !== JSON.stringify(provenance, null, 2) + "\n") {
        console.error(`differs ${provenanceFile}`);
        bad++;
    }
    for (const name of fs.readdirSync(outDir)) {
        if (!name.endsWith(".json") || name === "PROVENANCE.json") continue;
        if (!expected.has(name)) {
            console.error(`unexpected ${path.join(outDir, name)}`);
            bad++;
        }
    }
    if (bad > 0) {
        console.error(`${bad} golden(s) differ from the oracle`);
        process.exit(1);
    }
    console.log(`${goldens.length} goldens match the oracle`);
} else {
    fs.mkdirSync(outDir, { recursive: true });
    for (const golden of goldens) {
        fs.writeFileSync(path.join(outDir, `${golden.scenario}.json`), formatGolden(golden));
    }
    fs.writeFileSync(path.join(outDir, "PROVENANCE.json"), JSON.stringify(provenance, null, 2) + "\n");
    const bytes = goldens.reduce((n, g) => n + g.steps.reduce((m, s) => m + s.out.length, 0), 0);
    console.log(`wrote ${goldens.length} goldens (${bytes} recorded bytes) to ${path.relative(repo, outDir)}`);
}
