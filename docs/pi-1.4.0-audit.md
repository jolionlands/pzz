# Pi v0.85.1 → v1.4.0 source-level port delta

Read-only audit of the shipped JavaScript of two Pi coding-agent versions, for the Zig port `pz`
(which currently matches v0.85.1 exactly). Everything below is derived from reading the shipped
`dist/` JavaScript, `docs/`, and `v1.4.0/pi-coding-agent/CHANGELOG.md`. Every CHANGED item quotes
the changed text verbatim and names both versions' file paths. Where the code does not show
something, the item says UNKNOWN.

## 0. Scope, path map, method

| | OLD (v0.85.1) | NEW (v1.4.0) |
|---|---|---|
| coding agent | `v0.85.1/pi-coding-agent/dist/` | `v1.4.0/pi-coding-agent/dist/` |
| pi-ai | `v0.85.1/pi-coding-agent/node_modules/@earendil-works/pi-ai/` | `v1.4.0/pi-ai/` |
| pi-agent-core | `v0.85.1/pi-coding-agent/node_modules/@earendil-works/pi-agent-core/` | `v1.4.0/pi-agent-core/` |
| pi-tui | `v0.85.1/pi-coding-agent/node_modules/@earendil-works/pi-tui/` | `v1.4.0/pi-tui/` |
| pi-mcp | — (absent) | `v1.4.0/pi-mcp/` |
| pi-codemode | — (absent) | `v1.4.0/pi-codemode/` |
| pi-telemetry | — (no package; only `pi-coding-agent/dist/core/telemetry.js`) | `v1.4.0/pi-telemetry/` |
| changelog | — (absent) | `v1.4.0/pi-coding-agent/CHANGELOG.md` (654 KB) |

Method: `diff -ru` / `diff -u` on matching files, `grep -rn`, `sed -n`, plus the v1.4.0 CHANGELOG
(lines 1–677 cover 1.4.0 → 0.86.0, i.e. the whole delta window; 0.85.1 is at line 678).

**Package layout change (context for everything else):** in v0.85.1 the dependency packages live
inside `pi-coding-agent/node_modules/@earendil-works/`; in v1.4.0 they are hoisted to the workspace
root as sibling packages, and `pi-mcp`, `pi-codemode`, `pi-telemetry` are new. `pi-agent-core`'s
`dist/harness/**` and `dist/search/**` subtrees were **deleted** in v1.4.0 (the parallel sub-agent
runtime, which had its own retry policy and compaction module).

---

## 0.1 Executive summary — ranked by (1) what the model receives, (2) what the user sees

1. **The system prompt became a structured, sectioned transcript object** (L). v0.85.1 sent one flat
   string; v1.4.0 sends a `SystemMessage` with `sections`, `toolsAdded`, `toolsRemoved`, rendered as
   XML-ish blocks (`<tools>`, `<rules>`, `<docs>`, `<project_context>`, `<skills>`, `<cwd>`).
   Every provider adapter changed shape.
2. **`Context` → `TranscriptContext`; system prompt and tools are no longer request fields** (L).
   They are folded into a leading system message; mid-conversation prompt/tool changes are new.
3. **MCP + codemode + tool_search are new subsystems** (L). v0.85.1 has no MCP client at all.
4. **The tool set is unchanged in name/description/schema** (S) — but the *pipeline* around it is new:
   `exposure`, `namespace`, `outputSchema`/`structuredContent`, `isError`, `reachesTools`.
5. **Tool selection semantics changed**: `--tools` gained `*` patterns and `+name`/`-name` modifiers;
   `defaultTools` in settings.json gained the same (L, user-visible).
6. **Retry gained a backoff cap** (`retry.maxAgentDelayMs`, 60 s) and a much larger retryable-error
   pattern table (M).
7. **Compaction summaries no longer use a fixed token cap** — they use the model's output limit (M).
8. **Session files gained two entry kinds** (`usage`, `context_edit`) and a `system` message role (M/L).
9. **TUI defaults changed**: `tuiMode` default flipped from `regular` to `fullscreen` (M, user-visible).
10. **`-p` now exits 1 with a stderr warning when the response was truncated** (S, user-visible).

---

## A. Default system prompt text and assembly

### A.1 The builder itself — **CHANGED** (L)

| | OLD | NEW |
|---|---|---|
| file | `v0.85.1/pi-coding-agent/dist/core/system-prompt.js` (117 lines) | `v1.4.0/pi-coding-agent/dist/core/system-prompt.js` (151 lines) |

OLD exported one function, `buildSystemPrompt(options) -> string`. NEW exports five:

* `normalizeBuildSystemPromptOptions(input)`
* `buildSystemPromptSections(input) -> Record<string,string>`
* `buildSystemPromptState(input) -> { content, sections }`
* `buildSystemPrompt(input) -> string` (renders the state)
* `diffSystemPromptSections(previous, current)` (NEW only)

### A.2 The default prompt text — **CHANGED** (M)

OLD, `v0.85.1/pi-coding-agent/dist/core/system-prompt.js` (one flat template literal):

```
You are an expert coding assistant operating inside pi, a coding agent harness. You help users by reading files, executing commands, editing code, and writing new files.

Available tools:
${toolsList}

In addition to the tools above, you may have access to other custom tools depending on the project.

Guidelines:
${guidelines}

Pi documentation (read only when the user asks about pi itself, its SDK, extensions, themes, skills, or TUI):
- Main documentation: ${readmePath}
- Additional docs: ${docsPath}
- Examples: ${examplesPath} (extensions, custom tools, SDK)
- When reading pi docs or examples, resolve docs/... under Additional docs and examples/... under Examples, not the current working directory
- When asked about: extensions (docs/extensions.md, examples/extensions/), themes (docs/themes.md), skills (docs/skills.md), prompt templates (docs/prompt-templates.md), TUI components (docs/tui.md), keybindings (docs/keybindings.md), SDK integrations (docs/sdk.md), custom providers (docs/custom-provider.md), adding models (docs/models.md), pi packages (docs/packages.md), environment variables (docs/environment-variables.md)
- When working on pi topics, read the docs and examples, and follow .md cross-references before implementing
- Always read pi .md files completely and follow links to related docs (e.g., tui.md for TUI API details)
```

NEW, `v1.4.0/pi-coding-agent/dist/core/system-prompt.js:82-95` — same preamble text, but the
`Available tools:` / `Guidelines:` headers are gone and each block becomes a named section:

```js
        promptSections.preamble =
            "You are an expert coding assistant operating inside pi, a coding agent harness. You help users by reading files, executing commands, editing code, and writing new files.";
        const visibleTools = declaredTools.filter((name) => !!toolSnippets[name]);
        const tools = visibleTools.length > 0 ? visibleTools.map((name) => `- ${name}: ${toolSnippets[name]}`).join("\n") : "(none)";
        promptSections.tools = `${tools}\n\nIn addition to the tools above, you may have access to other custom tools depending on the project.`;
        promptSections.rules = buildRules(declaredTools, toolGuidelines, promptGuidelines);
```

and the docs section gains two entries (`v1.4.0/.../system-prompt.js:88-95`):

```
- When asked about: extensions (docs/extensions.md, examples/extensions/), themes (docs/themes.md), skills (docs/skills.md), prompt templates (docs/prompt-templates.md), TUI components (docs/tui.md), keybindings (docs/keybindings.md), SDK integrations (docs/sdk.md), custom providers (docs/custom-provider.md), adding models (docs/models.md), pi packages (docs/packages.md), environment variables (docs/environment-variables.md), MCP servers (docs/mcp.md), codemode scripts and non-LLM models such as classifiers and image models (docs/codemode.md)
```

### A.3 How the sections are rendered into the request — **CHANGED** (L)

NEW `v1.4.0/pi-coding-agent/dist/core/system-prompt.js:115-119`:

```js
    const sections = { preamble: promptSections.preamble };
    for (const [name, content] of Object.entries(promptSections)) {
        if (name !== "preamble")
            sections[name] = `<${name}>\n${content}\n</${name}>`;
    }
    return sections;
```

So the model now receives (default prompt, no custom prompt, tools `read, bash, edit, write`):

```
You are an expert coding assistant operating inside pi, a coding agent harness. …

<tools>
- read: Read file contents
- bash: Execute bash commands (ls, grep, find, etc.)
- edit: Make precise file edits with exact text replacement, including multiple disjoint edits in one call
- write: Create or overwrite files

In addition to the tools above, you may have access to other custom tools depending on the project.
</tools>

<rules>
- Use bash for file operations like ls, rg, find
- Use read to examine files instead of cat or sed.
- Use edit for precise changes (edits[].oldText must match exactly)
- …
- Be concise in your responses
- Show file paths clearly when working with files
</rules>

<docs>
Pi documentation (read only when the user asks about pi itself, its SDK, extensions, themes, skills, or TUI):
…
</docs>

<cwd>
/abs/path
</cwd>
```

Rendering helper, NEW `v1.4.0/pi-ai/dist/utils/text.js:11-18` (file absent in OLD):

```js
export function getSystemMessageText(message) {
    const parts = [contentText(message.content)];
    for (const text of Object.values(message.sections ?? {})) {
        if (text !== null)
            parts.push(text);
    }
    return parts.filter((part) => part.length > 0).join("\n\n");
}
```

Mid-conversation prompt updates are rendered by a second helper, NEW `v1.4.0/pi-ai/dist/utils/text.js:24-34`:

```js
export function renderSystemMessageUpdate(message) {
    const parts = [];
    const text = contentText(message.content);
    if (text.length > 0)
        parts.push(text);
    for (const [name, value] of Object.entries(message.sections ?? {})) {
        parts.push(value === null
            ? `Removed system prompt section "${name}".`
            : `Updated system prompt section "${name}":\n\n${value}`);
    }
    return parts.join("\n\n");
}
```

**Port effort: L** — this is a new data structure that flows through pi-ai, the agent core, the
session file, and every provider adapter.

### A.4 Rules assembly — **CHANGED** (S/M)

OLD (`v0.85.1/.../system-prompt.js`): one `guidelinesList`, order = file-op guideline → extension
`promptGuidelines` → `"Be concise in your responses"` → `"Show file paths clearly when working with files"`.
Tool guidelines were folded into `promptGuidelines` by the caller
(`v0.85.1/pi-coding-agent/dist/core/agent-session.js:738-770`, `_rebuildSystemPrompt`).

NEW (`v1.4.0/.../system-prompt.js:31-66`, `buildRules`): order = file-op guideline → **per-tool
guidelines in `selectedTools` order** → extension `promptGuidelines` → the two always-on rules.
All rules are trimmed and de-duplicated on the trimmed string. NEW also accepts
`toolGuidelines` and `hiddenTools` separately.

The file-operation guideline text is **UNCHANGED**:

```
Use bash or PowerShell for file operations like listing, searching, and finding files
Use PowerShell for file operations like listing, searching, and finding files
Use bash for file operations like ls, rg, find
```

### A.5 Context files (`AGENTS.md` etc.) — **UNCHANGED** in content, **CHANGED** in wrapper (S)

Discovery list identical in both: `v0.85.1/.../core/resource-loader.js:33` and
`v1.4.0/.../core/resource-loader.js:116`:

```js
    const candidates = ["AGENTS.override.md", "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD"];
```

OLD wrapper (`v0.85.1/.../system-prompt.js`):

```js
            prompt += "\n\n<project_context>\n\n";
            prompt += "Project-specific instructions and guidelines:\n\n";
            for (const { path: filePath, content } of contextFiles) {
                prompt += `<project_instructions path="${filePath}">\n${content}\n</project_instructions>\n\n`;
            }
            prompt += "</project_context>\n";
```

NEW wrapper (`v1.4.0/.../system-prompt.js:25-30`):

```js
function renderProjectContext(contextFiles) {
    return [
        "Project-specific instructions and guidelines:",
        ...contextFiles.map(({ path, content }) => `<project_instructions path="${path}">\n${content}\n</project_instructions>`),
    ].join("\n\n");
}
```

…which is then wrapped as `<project_context>\n…\n</project_context>` by A.3.

**CHANGED (bug fix only):** NEW fixes a symlinked `AGENTS.md` in a nested git worktree
(`v1.4.0/.../core/resource-loader.js:177-182`):

```js
        // Compare the directory's real path, not the file's: a worktree AGENTS.md that
        // symlinks to the main repo's file resolves to the shadowed path itself.
        const isShadowed = shadowedContextFile !== undefined &&
            contextFile !== null &&
            join(canonicalizePath(currentDir), basename(contextFile.path)) === shadowedContextFile;
```

### A.6 Skills — **CHANGED** (S)

`formatSkillsForPrompt` is otherwise byte-identical
(`v0.85.1/.../core/skills.js:277-301` vs `v1.4.0/.../core/skills.js:277-305`). The skill block text
is unchanged:

```
The following skills provide specialized instructions for specific tasks.
Use the read tool to load a skill's file when the task matches its description.
When a skill file references a relative path, resolve it against the skill directory (parent of SKILL.md / dirname of the path) and use that absolute path in tool commands.

<available_skills>
  <skill>
    <name>…</name>
    <description>…</description>
    <location>…</location>
  </skill>
</available_skills>
```

CHANGED — a third "indirect" variant when the reader tool is hidden
(`v1.4.0/.../core/skills.js:287-289`):

```js
        fileReadTool === "read"
            ? "Use the read tool to load a skill's file when the task matches its description."
            : fileReadTool === "bash"
                ? "Use bash to load a skill's file when the task matches its description."
                : "Load a skill's file when the task matches its description.",
```

and the reader selection is now `v1.4.0/.../system-prompt.js:102-104`:

```js
    const readers = ["read", "bash"];
    const skillFileReadTool = readers.find((tool) => declaredTools.includes(tool)) ??
        (readers.some((tool) => selectedTools.includes(tool)) ? "indirect" : undefined);
```

### A.7 `--system-prompt` / `--append-system-prompt` — **UNCHANGED** flags, **CHANGED** placement (S)

Flag help text identical in both (`v0.85.1/.../cli/args.js:272-273`, `v1.4.0/.../cli/args.js:297-298`):

```
  --system-prompt <text>         System prompt (default: coding assistant prompt)
  --append-system-prompt <text>  Append text or file contents to the system prompt (can be used multiple times)
```

`--append-system-prompt` is repeatable in both and the parts are joined with `"\n\n"`
(`v0.85.1/.../core/agent-session.js:754`, `v1.4.0/.../core/agent-session.js:1296`).
In NEW the appended text becomes its own `<addendum>` section
(`v1.4.0/.../system-prompt.js:97-98`: `promptSections.addendum = appendSystemPrompt;`);
in OLD it was appended inline (`appendSection = appendSystemPrompt ? \`\n\n${appendSystemPrompt}\` : ""`).

`--system-prompt` still replaces the whole default prompt. NEW additionally supports a
**forced** prompt from a `before_agent_start` handler (`forceSystemPrompt`), projected onto the
request without changing the transcript — see `v1.4.0/.../core/agent-session.js:1355-1377`.

### A.8 Prompt templates — **CHANGED** (S, diagnostics only)

`v0.85.1/.../core/prompt-templates.js` vs `v1.4.0/.../core/prompt-templates.js`: template *content*
and frontmatter handling are unchanged; NEW returns `{ templates, diagnostics }` instead of a bare
array and surfaces read/parse failures as warnings:

```js
        diagnostics.push({ type: "warning", message, path: filePath });
```

NEW also keeps quoted empty strings as arguments (`hasToken` flag). Not model-visible.

---

## B. Built-in tools

### B.1 Tool names, descriptions, JSON schemas — **UNCHANGED** (S)

`v0.85.1/pi-coding-agent/dist/core/tools/index.js` and
`v1.4.0/pi-coding-agent/dist/core/tools/index.js` are **byte-identical** (empty `diff -u`).
Same set, same defaults:

```js
export const allToolNames = new Set([
    "read", "bash", "powershell", "edit", "write", "grep", "find", "ls",
]);
```

Default active set (same in both): `read, bash, edit, write`
(`createCodingToolDefinitions`, `createCodingTools`); read-only set `read, grep, find, ls`.

Tool descriptions and parameter schemas are **identical** in both versions. Verbatim examples
(`v1.4.0/pi-coding-agent/dist/core/tools/*.js`, unchanged from v0.85.1):

* `read` — `description: \`Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, output is truncated to ${DEFAULT_MAX_LINES} lines or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.\``;
  schema `path: string`, `offset?: number`, `limit?: number`.
* `bash` — `description: \`Execute a ${config.shellName} command in the current working directory. Returns stdout and stderr. Output is truncated to last ${DEFAULT_MAX_LINES} lines or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.\``;
  schema `command: string`, `timeout?: number`.
* `edit` — `description: "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes."`;
  schema `path: string`, `edits: Array<{ oldText, newText }>`.
* `write` — `description: "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. Automatically creates parent directories."`;
  schema `path: string`, `content: string`.
* `grep` — `description: \`Search file contents for a pattern. Returns matching lines with file paths and line numbers. Respects .gitignore. Output is truncated to ${DEFAULT_LIMIT} matches or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first). Long lines are truncated to ${GREP_MAX_LINE_LENGTH} chars.\``;
  schema `pattern`, `path?`, `glob?`, `ignoreCase?`, `literal?`, `context?`, `limit?` (default 100).
* `find` — `description: \`Search for files by glob pattern. Returns matching file paths relative to the search directory. Respects .gitignore. Output is truncated to ${DEFAULT_LIMIT} results or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first).\``; schema `pattern`, `path?`, `limit?` (default 1000).
* `ls` — `description: \`List directory contents. Returns entries sorted alphabetically, with '/' suffix for directories. Includes dotfiles. Output is truncated to ${DEFAULT_LIMIT} entries or ${DEFAULT_MAX_BYTES / 1024}KB (whichever is hit first).\``; schema `path?`, `limit?` (default 500).
* `powershell` — unchanged (file identical; only `bash.js` changed for it).

`powershll`, `find.js`, `ls.js` are **byte-identical** between versions.

### B.2 `bash` — **CHANGED** (M)

`v0.85.1/pi-coding-agent/dist/core/tools/bash.js` → `v1.4.0/pi-coding-agent/dist/core/tools/bash.js`

* **Non-zero exit is now an error *result*, not a thrown error.** OLD:

```js
                if (exitCode !== 0 && exitCode !== null) {
                    throw new Error(appendStatus(outputText, `Command exited with code ${exitCode}`));
                }
                return { content: [{ type: "text", text: outputText }], details };
```

NEW (`v1.4.0/.../bash.js:281-300`):

```js
                if (exitCode === null) {
                    throw new Error(appendStatus(outputText, "Command terminated without an exit code"));
                }
                const wallTimeSeconds = Math.round((performance.now() - startedAt) / 100) / 10;
                const fullOutput = await output.readFullOutput(STRUCTURED_OUTPUT_MAX_BYTES);
                const structuredContent = { output: fullOutput.content, truncated: fullOutput.truncated, …, exit_code: exitCode, wall_time_seconds: wallTimeSeconds };
                if (exitCode !== 0) {
                    return {
                        content: [{ type: "text", text: appendStatus(outputText, `Command exited with code ${exitCode}`) }],
                        details,
                        structuredContent,
                        isError: true,
                    };
                }
                return { content: [{ type: "text", text: outputText }], details, structuredContent };
```

  The model-visible text `Command exited with code N` is **UNCHANGED**; only the transport
  (error result vs. thrown error) changed.
* **Signal-killed shells now report 128+signal** (`v1.4.0/.../bash.js:110-113`):

```js
                // A signal-killed shell has no exit code. Use the standard shell convention so
                // callers do not mistake the termination for a successful command.
                const signalCode = child.signalCode;
                return { exitCode: exitCode ?? (signalCode ? 128 + (osConstants.signals[signalCode] ?? 0) : 1) };
```
* **New structured output schema** (`v1.4.0/.../bash.js:40-48`), consumed by codemode scripts:

```js
const bashOutputSchema = Type.Object({
    output: Type.String({ description: "Combined stdout and stderr, possibly truncated" }),
    truncated: Type.Boolean(),
    full_output_path: Type.Optional(Type.String({ description: "Full output, when truncated" })),
    exit_code: Type.Number(),
    wall_time_seconds: Type.Number(),
});
```
  `STRUCTURED_OUTPUT_MAX_BYTES = 1024 * 1024`.
* **Constrained sampling is now unconditional** (`v1.4.0/.../bash.js:171`):
  OLD `constrainedSampling: getExperimentalToolSampling(),` → NEW
  `constrainedSampling: { type: "json_schema", strict: "prefer" },`.
  The same replacement happened in `edit.js`, `write.js`, `read.js`.

### B.3 `read` — **CHANGED** (M)

`v0.85.1/.../tools/read.js` → `v1.4.0/.../tools/read.js`

* New `outputSchema` for programmatic callers (`v1.4.0/.../read.js:25-28`):

```js
const readOutputSchema = Type.Union([
    Type.String(),
    Type.Object({ type: Type.Literal("image"), data: Type.String(), mimeType: Type.String(), note: Type.String() }),
]);
```
* Image resize now honours the model's image limits (`v1.4.0/.../read.js:87-90`):
```js
                            const processed = await processImage(buffer, mimeType, {
                                autoResizeImages,
                                resizeOptions: ctx?.model?.inputLimits?.images?.resize ?? fallbackResizeOptions,
                            });
```
  (OLD: `processImage(buffer, mimeType, { autoResizeImages })`.)

### B.4 `grep` — **CHANGED** (S)

`v1.4.0/pi-coding-agent/dist/core/tools/grep.js:93-95`:

```js
                        // --no-config: the tool contract (literal, glob, limit, ...) must not depend on
                        // ambient user config like RIPGREP_CONFIG_PATH. Users can customize via bash or extensions.
                        const args = ["--no-config", "--json", "--line-number", "--color=never", "--hidden"];
```

### B.5 Truncation — **CHANGED** (S)

NEW `v1.4.0/pi-coding-agent/dist/core/tools/truncate.js:219-245` adds a middle-cut helper:

```js
/**
 * Keep the start and the end of `content`, half of `maxBytes` each, and replace the middle with a
 * `…N chars truncated…` marker, like Codex does for tool output. Cuts only at character boundaries.
 */
export function truncateMiddle(content, maxBytes) {
```

used by the MCP result limiter (see G.1). Also new: `OutputAccumulator.readFullOutput(maxBytes)`
(`v1.4.0/.../tools/output-accumulator.js:115-147`), which returns the first and last `maxBytes/2`
around an omission marker `[... N bytes omitted ...]`.

### B.6 Tool result plumbing — **CHANGED** (M)

`v0.85.1/.../tools/tool-definition-wrapper.js` → `v1.4.0/.../tools/tool-definition-wrapper.js`:

```js
+        outputSchema: definition.outputSchema,
```

and the context factory is now per-call:

```js
-        execute: (toolCallId, params, signal, onUpdate, ctx) => definition.execute(toolCallId, params, signal, onUpdate, ctx ?? ctxFactory?.()),
+        execute: (toolCallId, params, signal, onUpdate, ctx) => definition.execute(toolCallId, params, signal, onUpdate, ctx ?? ctxFactory?.(toolCallId, signal)),
```

`ExtensionContext` was renamed `ExtensionToolContext` (type-only).

### B.7 New tools — **NEW IN v1.4.0**

| tool | file | default | notes |
|---|---|---|---|
| `codemode` | `v1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js` | inactive (`defaultActive: false`) | see G.2 |
| `tool_search` | `v1.4.0/pi-coding-agent/dist/extensions/tool-search/tool.js` | inactive | see G.4 |
| `mcp__<server>__<tool>` | `v1.4.0/pi-coding-agent/dist/extensions/mcp/tools.js` | inactive unless `exposure: "direct"` | see G.1 |
| `list_mcp_resources`, `list_mcp_resource_templates`, `read_mcp_resource` | `v1.4.0/pi-coding-agent/dist/extensions/mcp/resources.js` | inactive | see G.1 |

There is **no** `ask_question` tool in either version's built-in set (the CLI help mentions it only as
an example of `--exclude-tools`); it is not present in `v0.85.1/pi-coding-agent/dist/core/tools/`
nor in `v1.4.0/pi-coding-agent/dist/core/tools/`.

---

## C. Provider request building in pi-ai per API

Paths: OLD `v0.85.1/pi-coding-agent/node_modules/@earendil-works/pi-ai/dist/` ·
NEW `v1.4.0/pi-ai/dist/`

### C.1 Cross-cutting — **CHANGED** (L)

**C.1.1 `Context` → `TranscriptContext`.** NEW file `v1.4.0/pi-ai/dist/utils/transcript.js:23-28`:

```js
export function normalizeContext(context) {
    const initialMessage = createInitialSystemMessage(context.systemPrompt, context.tools);
    const messages = initialMessage ? [initialMessage, ...context.messages] : context.messages;
    return { messages };
}
```

and `v1.4.0/pi-ai/dist/types.d.ts:555-558`:

```ts
export type TranscriptContext = {
    messages: Message[];
    readonly [transcriptContextBrand]: true;
};
```

CHANGELOG 0.99.0: *"Changed inherited pi-ai provider stream inputs from `Context` to normalized
`TranscriptContext` values. Custom providers must read system prompts and tool declarations from
`context.messages` …"*.

**C.1.2 `SystemMessage` joins the message union.** OLD
`v0.85.1/.../pi-ai/dist/types.d.ts:347`: `export type Message = UserMessage | AssistantMessage | ToolResultMessage;`
NEW `v1.4.0/pi-ai/dist/types.d.ts:436`: `export type Message = SystemMessage | UserMessage | AssistantMessage | ToolResultMessage;`

NEW `v1.4.0/pi-ai/dist/types.d.ts:346-362`:

```ts
export interface SystemMessage {
    role: "system";
    /** Instruction text. On the leading message this is the base prompt; later, additional instructions. */
    content: string | TextContent[];
    sections?: Record<string, string | null>;
    /** Complete definitions of tools that become available at this point. */
    toolsAdded?: Tool[];
    /** Tools that stop being available at this point. */
    toolsRemoved?: ToolReference[];
    timestamp: number;
}
```

**C.1.3 Mid-conversation system messages** (`v1.4.0/pi-ai/dist/utils/transcript.js:96-104`):

```js
export function resolveTranscript(context, supportsMidConvoSystemMessages) {
    return supportsMidConvoSystemMessages ? context : collapseSystemMessages(context);
}
```

New compat flags: `supportsMidConvoSystemMessages` (openai-completions / openai-responses /
anthropic / mistral), `supportsMidConvoToolAdditions` (openai-completions),
`supportsMidConvoToolChanges` (anthropic), `supportsMidConvoEffort` (openai-responses).

**C.1.4 Per-thinking-level sampling** — NEW `v1.4.0/pi-ai/dist/api/simple-options.js`:

```js
export function resolveSamplingParams(model, thinkingLevel, requestParams) {
    const effectiveThinkingLevel = clampThinkingLevel(model, thinkingLevel);
    const thinkingLevelParams = model.samplingParamsByThinkingLevel?.[effectiveThinkingLevel];
    return model.samplingParams || thinkingLevelParams || requestParams
        ? { ...model.samplingParams, ...thinkingLevelParams, ...requestParams }
        : undefined;
}
```

**C.1.5 Client identity replaces `getPiUserAgent()`.** OLD
`v0.85.1/.../pi-ai/dist/utils/pi-user-agent.js` deleted; NEW
`v1.4.0/pi-ai/dist/utils/identity.js`:

```js
export function formatUserAgent(identity) {
    const mode = identity?.userAgent ?? "detailed";
    if (typeof mode === "object")
        return mode.custom;
    if (mode === "short")
        return "pi";
    const product = `pi/${getClientVersion(identity)}`;
    …
}
```

**C.1.6 `parseToolCallArguments` replaces `parseStreamingJson`** for finished calls (NEW
`v1.4.0/pi-ai/dist/utils/json-parse.js`); used by openai-completions, openai-responses-shared,
anthropic-messages, mistral-conversations, bedrock.

**C.1.7 Removed compat flags / helpers.** `OpenAICompletionsCompat.deferredToolsMode` ("kimi")
and `AnthropicMessagesCompat.supportsToolReferences` removed; OLD
`v0.85.1/.../pi-ai/dist/utils/deferred-tools.js` (`splitDeferredTools`) deleted.

**C.1.8 New stream observer** — `v1.4.0/pi-ai/dist/types.d.ts`:

```ts
    onProviderStreamEvent?: (data: unknown, model: Model<Api>) => void | Promise<void>;
```

`TelemetryContext` renamed `TelemetrySpan` (`telemetryContext` → `telemetry`).

### C.2 openai-completions — **CHANGED** (M)

`v0.85.1/.../pi-ai/dist/api/openai-completions.js` → `v1.4.0/pi-ai/dist/api/openai-completions.js`

* **Fields:** no top-level request field added/removed. Kimi-style deferred tool messages replaced by
  transcript system messages (`v1.4.0/.../openai-completions.js:928`):
  `const text = i === 0 ? getSystemMessageText(msg) : renderSystemMessageUpdate(msg);`
* **Thinking / reasoning mapping: UNCHANGED.** All `thinkingFormat` branches and the
  `reasoning_effort` fallback are byte-identical:

```js
    else if (options?.reasoningEffort && model.reasoning && compat.supportsReasoningEffort) {
        // OpenAI-style reasoning_effort
        params.reasoning_effort = model.thinkingLevelMap?.[options.reasoningEffort] ?? options.reasoningEffort;
    }
```

  Default budgets unchanged (`v1.4.0/pi-ai/dist/api/simple-options.js`):

```js
export const MIN_ANSWER_TOKENS = 1024;
export const DEFAULT_THINKING_BUDGETS = {
    minimal: 1024,
    low: 2048,
    medium: 8192,
    high: 16384,
};
```

* **Cache controls: UNCHANGED.** `prompt_cache_key` / `prompt_cache_retention: "24h"` and the
  Anthropic-style `cache_control` breakpoint placement (system message, last tool, last
  user/assistant/tool message) are identical; `OPENAI_PROMPT_CACHE_KEY_MAX_LENGTH = 64` unchanged.
* **Max tokens: UNCHANGED.**

```js
        if (compat.maxTokensField === "max_tokens") {
            // Deprecated by OpenAI, but some OpenAI-compatible providers only accept max_tokens.
            params.max_tokens = options.maxTokens;
        }
        else {
            params.max_completion_tokens = options.maxTokens;
        }
```

* **Compat defaults CHANGED:**

```js
        supportsStrictMode: false,          // was: !isMoonshot && !isTogether && !isCloudflareAiGateway && !isNvidia
        sendSessionAffinityHeaders: isOpenRouter,   // was: false
        supportsMidConvoSystemMessages: false,
        supportsMidConvoToolAdditions: false,
```

### C.3 openai-responses — **CHANGED** (L)

`v0.85.1/.../pi-ai/dist/api/openai-responses.js` + `openai-responses-shared.js` → NEW same two files.

* **Added:** `configuration_update` items (`type:"configuration_update", reasoning:{effort}`);
  `additional_tools` items; text notices `renderIncrementalToolsNotice` / `renderToolRemovalNotice`;
  tool key `defer_loading` renamed `deferLoading` → `toolSearchResult`.
* **Removed:** `deferredTools` / `deferredToolsMode` plumbing.
* **Thinking mapping CHANGED** — effort is now sent as a `configuration_update` item and the
  request effort is pinned:

```js
    const effort = configurationUpdateEffort === undefined ? requestedEffort : CONFIGURATION_UPDATE_REQUEST_EFFORT;   // CONFIGURATION_UPDATE_REQUEST_EFFORT = "medium"
```

  and `reasoningSummary` alone now implies `"medium"`.
* **Cache controls CHANGED only by omission** (ChatGPT sign-in, non-`sk-` key):

```js
        prompt_cache_retention: omitUnsupportedFields ? undefined : getPromptCacheRetention(compat, cacheRetention),
        prompt_cache_options: omitUnsupportedFields ? undefined : getPromptCacheOptions(compat, cacheRetention),
```

  The helpers themselves are unchanged (`"24h"`, `{ttl:"30m"}`, `{mode:"explicit"}`).
* **Max tokens UNCHANGED:** `max_output_tokens = Math.max(options.maxTokens, OPENAI_RESPONSES_MIN_OUTPUT_TOKENS)`
  with `OPENAI_RESPONSES_MIN_OUTPUT_TOKENS = 16` — now additionally gated by `&& !omitUnsupportedFields`.

### C.4 anthropic-messages — **CHANGED** (L)

`v0.85.1/.../pi-ai/dist/api/anthropic-messages.js` → `v1.4.0/pi-ai/dist/api/anthropic-messages.js`

* **Added:** `tool_addition` / `tool_removal` content blocks; a stable placeholder tool
  `DEFERRED_TOOL_PLACEHOLDER` (`name:"__pi_deferred_placeholder__"`, `defer_loading:true`);
  beta `INLINE_TOOLS_BETA = "inline-tools-2026-09-15"`.
* **Removed:** `tool_reference` blocks inside `tool_result`; `defer_loading` on tool definitions;
  the `supportsToolReferences` flag and `defaultSupportsToolReferences()`.
* **Thinking mapping CHANGED** — `thinking:{type:"disabled"}` now takes precedence:

```js
    const thinkingDisabled = model.reasoning && options?.thinkingEnabled === false && model.thinkingLevelMap?.off !== null;
```

  `block_binding:{prefix_mismatch_behavior:"drop_block"}` and `output_config:{effort:"high"}` are
  UNCHANGED. Default budget UNCHANGED: `budget_tokens: options.thinkingBudgetTokens || 1024`.
* **Cache controls CHANGED** — the last breakpoint may now sit on a system message:

```js
    if (lastMessage.role === "user" || lastMessage.role === "system")
```

  and the breakpoint accepts `tool_addition` / `tool_removal` blocks. `getCacheControl` itself is
  unchanged (`{type:"ephemeral", ttl:"1h"}` for long retention).
* **Max tokens UNCHANGED:** `max_tokens: options?.maxTokens ?? model.maxTokens`.
* **Other:** one automatic retry with preferred tools non-strict when Anthropic rejects the strict
  tool set; Anthropic strict-keyword blacklist (`minimum`, `maximum`, …); workload-identity
  federation env vars; `claudeCodeVersion` `2.1.251` → `2.1.280`; session-affinity header
  `x-session-id` (openrouter) vs `x-session-affinity`.

### C.5 google-generative-ai / google-vertex — **CHANGED** (M)

`v0.85.1/.../pi-ai/dist/api/google-generative-ai.js`, `google-vertex.js`, `google-shared.js` → NEW same.

* `systemInstruction` now comes from the replayed leading system message
  (`getSystemMessageText(initialSystemMessage)`); tools from `getCurrentTools(context.messages)`.
* **Thinking mapping CHANGED** — no more `"off" → "high"` coercion; new family detection:

```js
export function usesGoogleThinkingLevel(model) {
    return /gemini-3(?:\.\d+)?-(?:pro|flash)/.test(id) || /gemini-(?:[4-9]|[1-9]\d)/.test(id) ||
        id === "gemini-flash-latest" || id === "gemini-flash-lite-latest" || /gemma-?4/.test(id);
}
```

* **Token budgets UNCHANGED** (`getGoogleBudget` identical: 2.5-pro 128/2048/8192/32768;
  2.5-flash-lite 512/2048/8192/24576).
* **Max tokens UNCHANGED:** `generationConfig.maxOutputTokens = options.maxTokens`.
* **Cache controls: UNKNOWN** — no cache field is present in either version's Google adapter.

### C.6 mistral-conversations — **CHANGED** (M)

`v0.85.1/.../pi-ai/dist/api/mistral-conversations.js` → `v1.4.0/.../mistral-conversations.js`

* System prompt no longer prepended by `buildChatPayload`; emitted in place from the transcript:

```js
            const text = index === 0 ? getSystemMessageText(msg) : renderSystemMessageUpdate(msg);
```

* **Thinking mapping CHANGED** — hardcoded model-id checks removed:

```js
    const effortMap = model.reasoning ? model.thinkingLevelMap : undefined;
    const reasoningEffort = effortMap ? (reasoning ? (effortMap[reasoning] ?? "high") : (effortMap.off ?? undefined)) : undefined;
```

  (i.e. `reasoning_effort` when a level map exists, `prompt_mode:"reasoning"` otherwise.)
* **Cache controls UNCHANGED:** `payload.promptCacheKey = options.sessionId` (wire `prompt_cache_key`).
* **Max tokens UNCHANGED:** `payload.maxTokens` → wire `max_tokens`.
* Streaming: timeout now covers response headers only; `finish_reason:"error"` message is now
  `"Provider stopped with: error (server error)"`.

### C.7 bedrock-converse-stream — **CHANGED** (M)

`v0.85.1/.../pi-ai/dist/api/bedrock-converse-stream.js` → `v1.4.0/.../bedrock-converse-stream.js`

* **Added:** `thinking.block_binding:{prefix_mismatch_behavior:"drop_block"}` +
  `anthropic_beta:["thinking-binding-controls-2026-08-01"]` for opus-4-7+/sonnet-5/haiku-5/fable-5
  (not GovCloud); `reasoning:{effort}` (gpt-*) / `reasoning_effort` (gpt-oss) on
  `additionalModelRequestFields`.
* **Cache controls UNCHANGED:**

```js
        cachePoint: { type: CachePointType.DEFAULT, ...(cacheRetention === "long" ? { ttl: CacheTTL.ONE_HOUR } : {}) }
```

* **Max tokens UNCHANGED:**
  `inferenceConfig.maxTokens = options.maxTokens ?? (isAnthropicClaudeModel(model) ? model.maxTokens : undefined)`.
* Messages: `withoutInitialSystemMessage(context.messages)`; tools from `getCurrentTools`; Claude
  error tool results with images are split out.

### C.8 openai-codex-responses — **CHANGED** (M)

`v0.85.1/.../pi-ai/dist/api/openai-codex-responses.js` → `v1.4.0/.../openai-codex-responses.js`

* `instructions` now come from the leading system message (`instructions || "You are a helpful assistant."`).
* **Thinking mapping CHANGED:**

```js
    else if (model.reasoning && model.thinkingLevelMap?.off !== null) {
        body.reasoning = { effort: model.thinkingLevelMap?.off ?? "none" };
    }
```

* **Cache controls UNCHANGED:** `prompt_cache_key: cacheSessionId` (64-char clamp).
* **Max tokens:** none sent in either version — UNCHANGED.

### C.9 azure — **CHANGED** (M)

`v0.85.1/.../pi-ai/dist/api/azure-openai-responses.js` + `providers/azure-openai-responses.js` →
NEW `v1.4.0/pi-ai/dist/api/azure-openai-responses.js`, NEW `api/azure-openai-config.js`, NEW
`providers/azure.js`.

* Provider id renamed `azure-openai-responses` → `azure`; the provider now also serves
  `openai-completions` (Foundry Chat Completions). `DEFAULT_AZURE_API_VERSION = "v1"` unchanged
  (moved into `azure-openai-config.js`).
* **Thinking mapping CHANGED:**

```js
    const reasoningEffort = options?.reasoningEffort ?? (options?.reasoningSummary ? "medium" : undefined);
```

* **Cache controls UNCHANGED:** `prompt_cache_key: clampOpenAIPromptCacheKey(options?.sessionId)`.
* **Max tokens UNCHANGED:** `max_output_tokens = Math.max(options.maxTokens, OPENAI_RESPONSES_MIN_OUTPUT_TOKENS)`.

### C.10 pi-messages — payload **UNCHANGED**, headers **CHANGED** (S)

`v0.85.1/.../pi-ai/dist/api/pi-messages.js` → `v1.4.0/.../pi-messages.js`. Payload identical
(`{ model, context, options: { temperature, maxTokens, reasoning, cacheRetention, sessionId, toolChoice } }`);
only the headers changed to `getIdentityHeaders(model, options?.identity)` and
`onProviderStreamEvent` was added.

### C.11 New APIs / providers in v1.4.0 — **NEW** (L)

New API adapters: `api/openai-decisions.js` (`POST /v1/decisions`, `{model,input,questions}`),
`api/llama-cpp-classify.js`, `api/typesafe-system-one.js`, `api/cloudflare-workers-ai-system-one.js`,
`api/system-one-shared.js`, `api/classifier-shared.js`.

New providers: `providers/meta.js` (`meta`, openai-responses), `providers/typesafe.js`,
`providers/azure.js`, `providers/openrouter-api.js`, `providers/opencode-headers.js`.

Provider→API change: `kimi-coding` moved from `anthropic-messages` (`https://api.kimi.com/coding`)
to `openai-completions` (`https://api.kimi.com/coding/v1`).

---

## D. Agent loop

### D.1 Retry

**D.1.1 Settings keys — CHANGED** (one new key). NEW `v1.4.0/pi-coding-agent/dist/core/settings-defaults.js:17-24`:

```js
    retry: {
        enabled: true,
        maxRetries: 3,
        baseDelayMs: 2000,
        maxAgentDelayMs: DEFAULT_MAX_AGENT_RETRY_DELAY_MS,
        provider: {
            maxRetryDelayMs: 60000,
        },
    },
```

OLD `v0.85.1/pi-coding-agent/dist/core/settings-manager.js:592-598`:

```js
    getRetrySettings() {
        return {
            enabled: this.getRetryEnabled(),
            maxRetries: this.settings.retry?.maxRetries ?? 3,
            baseDelayMs: this.settings.retry?.baseDelayMs ?? 2000,
        };
    }
```

| key | OLD | NEW | status |
|---|---|---|---|
| `retry.enabled` | `true` | `true` | UNCHANGED |
| `retry.maxRetries` | `3` | `3` | UNCHANGED |
| `retry.baseDelayMs` | `2000` | `2000` | UNCHANGED |
| `retry.maxAgentDelayMs` | — | `60000` | **CHANGED (new)** |
| `retry.provider.maxRetryDelayMs` | `60000` | `60000` | UNCHANGED |
| `retry.maxDelayMs` | legacy migration only | `deprecated: true` in the new JSON schema | CHANGED (schema) |

**D.1.2 Classification — CHANGED** (pattern tables; predicate unchanged). Predicate byte-identical
(`v0.85.1/.../pi-ai/dist/utils/retry.js:167-174` ≡ `v1.4.0/pi-ai/dist/utils/retry.js:202-209`):

```js
export function isRetryableAssistantError(message) {
    if (message.stopReason !== "error" || !message.errorMessage)
        return false;
    const errorMessage = message.errorMessage;
    if (NON_RETRYABLE_PROVIDER_LIMIT_ERROR_PATTERN.test(errorMessage))
        return false;
    return RETRYABLE_PROVIDER_ERROR_PATTERN.test(errorMessage);
}
```

Pattern table diff (`v0.85.1/.../pi-ai/dist/utils/retry.js` → `v1.4.0/pi-ai/dist/utils/retry.js`):

```diff
-    "429", "500", "502", "503", "504", "524",
-    "service.?unavailable",
+    // Status codes must not be part of a longer word or number, e.g. a request id or byte count (#11057).
+    "(?<![a-z0-9])(?:429|500|502|503|504|520|524)(?![a-z0-9])",
+    // Also matches "The service is temporarily unavailable" (#10965).
+    "service.?(?:is.?)?(?:temporarily.?)?unavailable",
+    "server_busy", "servers are currently busy", "currently experiencing high demand",
+    "model is at capacity",
+    "unable to forward upstream", "upstream.?request.?failed", "upstream_stream_read_error",
+    "stream was interrupted", "http/?2 stream failed",
+    "request to \\S+ failed, reason:",
+    "stream disconnected before completion", "pending stream has been canceled",
+    "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable",
```

Non-retryable table gains two ChatGPT-subscription codes
(`v1.4.0/pi-ai/dist/utils/retry.js:19-25`):

```js
    // Sign in with ChatGPT: the subscription's shared usage limit, which resets
    // after hours rather than seconds.
    "subscription_sharing_usage_limit_exceeded",
    // Sign in with ChatGPT on a ChatGPT Business plan: a usage limit set by the
    // workspace admin. Only the admin can raise it.
    "subscription_sharing_workplace_individual_usage_limit_exceeded",
```

`isRetryableProviderError` (HTTP status classification) is byte-identical in both
(`v0.85.1/.../pi-ai/dist/utils/provider-retry.js:2-21` ≡ `v1.4.0/.../provider-retry.js:2-21`).

**D.1.3 Backoff — CHANGED** (M). NEW helper, absent in OLD
(`v1.4.0/pi-ai/dist/utils/retry.js:107-112`):

```js
export const DEFAULT_MAX_AGENT_RETRY_DELAY_MS = 60_000;
export function retryDelayMs(policy, attempt) {
    const delay = policy.baseDelayMs * 2 ** Math.max(0, attempt - 1);
    const safeDelay = Number.isSafeInteger(delay) ? delay : Number.MAX_SAFE_INTEGER;
    return Math.min(safeDelay, policy.maxAgentDelayMs ?? DEFAULT_MAX_AGENT_RETRY_DELAY_MS);
}
```

Call site: OLD `v0.85.1/.../core/agent-session.js:2301`
`const delayMs = settings.baseDelayMs * 2 ** (this._retryAttempt - 1);` →
NEW `v1.4.0/.../core/agent-session.js:3101` `const delayMs = retryDelayMs(settings, this._retryAttempt);`

Provider-level retry: NEW adds `noRetryStatuses` (`v1.4.0/pi-ai/dist/utils/provider-retry.js:89`)
and finite-value checks for `Retry-After`.

**D.1.4 User-visible retry text — UNCHANGED** (S). Identical in both:
`` `Retrying (${attempt}/${maxAttempts}) in ${seconds}s... (${keyText("app.interrupt")} to cancel)` ``
(`.../modes/interactive/components/status-indicator.js:30`);
`` `Retry failed after ${event.attempt} attempts: ${event.finalError || "Unknown error"}` ``;
`` `Aborted after ${retryAttempt} retry attempt${retryAttempt > 1 ? "s" : ""}` ``;
`finalError: "Retry cancelled"`.

### D.2 Context overflow and compaction

**D.2.1 Trigger — UNCHANGED** (S). `v0.85.1/.../compaction/compaction.js:160-164` ≡
`v1.4.0/.../compaction/compaction.js:173-177`:

```js
export function shouldCompact(contextTokens, contextWindow, settings) {
    if (!settings.enabled)
        return false;
    return contextTokens > contextWindow - settings.reserveTokens;
}
```

Defaults UNCHANGED: `compaction.reserveTokens 16384`, `compaction.keepRecentTokens 20000`,
`branchSummary.reserveTokens 16384`. **CHANGED:** NEW adds per-model overrides
`compaction.modelOverrides["<provider>/<modelId>"]` (`v1.4.0/.../core/settings-manager.js:643-659`),
resolved via `getCompactionTokenSetting(field, model)` with validation errors such as
`Invalid compaction.${field} setting: ${String(ordinary)}. Expected a non-negative safe integer.`

**D.2.2 Cut point — CHANGED** (L). OLD `v0.85.1/.../compaction/compaction.js:308-352`:

```js
        if (accumulatedTokens >= keepRecentTokens) {
            for (let c = 0; c < cutPoints.length; c++) {
                if (cutPoints[c] >= i) { cutIndex = cutPoints[c]; break; }
            }
            break;
        }
```

NEW `v1.4.0/.../compaction/compaction.js:555-580` (`findProjectedCutPoint`):

```js
        if (accumulatedTokens >= keepRecentTokens) {
            exceededBudget = true;
            cutIndex = cutPoints.find((candidate) => candidate >= i) ?? cutPoints[cutPoints.length - 1];
            break;
        }
```

NEW also adds `case "system":` to the token estimator and a projection-based `prepareCompaction`
(`buildSessionContext` → `buildSessionProjection`).

**D.2.3 Summary wrapper message — UNCHANGED** (S). `v0.85.1/.../core/messages.js:7-17` ≡
`v1.4.0/.../core/messages.js:7-17`:

```js
export const COMPACTION_SUMMARY_PREFIX = `The conversation history before this point was compacted into the following summary:\n\n<summary>\n`;
```

`COMPACTION_SUMMARY_SUFFIX = \`\n</summary>\``, `BRANCH_SUMMARY_PREFIX`/`_SUFFIX` and the
split-turn marker `**Turn Context (split turn):**` are identical.

**D.2.4 Summarization system prompt — UNCHANGED** (S). `v0.85.1/.../compaction/utils.js:139-141` ≡
`v1.4.0/.../compaction/utils.js:145-147`:

```js
export const SUMMARIZATION_SYSTEM_PROMPT = `You are a context summarization assistant. Your task is to read a conversation between a user and an AI assistant, then produce a structured summary following the exact format specified.

Do NOT continue the conversation. Do NOT respond to any questions in the conversation. ONLY output the structured summary.`;
```

`SUMMARIZATION_PROMPT`, `UPDATE_SUMMARIZATION_INSTRUCTIONS`, `UPDATE_SUMMARIZATION_PROMPT`,
`BRANCH_SUMMARY_PROMPT`/`_PREAMBLE` are byte-identical.

**D.2.5 Summary max-token logic — CHANGED** (M). OLD `v0.85.1/.../compaction/compaction.js:495`:

```js
    const maxTokens = Math.min(Math.floor(0.8 * reserveTokens), model.maxTokens > 0 ? model.maxTokens : Number.POSITIVE_INFINITY);
```

NEW `v1.4.0/.../compaction/compaction.js:513-516` — the parameter is ignored:

```js
export async function generateSummaryWithUsage(currentMessages, model,
// Unused. Kept for existing callers; summaries use the model's output limit (#9512).
_reserveTokens, apiKey, headers, signal, customInstructions, previousSummary, thinkingLevel, streamFn, env, retry, callbacks, sessionId) {
```

The branch-summary 4096-token cap was removed the same way. CHANGELOG 1.4.0: *"Summaries without a
fixed output cap: compaction and branch summaries use the model's output limit, so long reasoning no
longer makes them fail."*

**D.2.6 Turn-prefix prompt — CHANGED** (S/M). OLD `v0.85.1/.../compaction/compaction.js:587`:

```js
const TURN_PREFIX_SUMMARIZATION_PROMPT = `This is the PREFIX of a turn that was too large to keep. The SUFFIX (recent work) is retained.

Summarize the prefix to provide context for the retained suffix:
```

NEW `v1.4.0/.../compaction/compaction.js:666`:

```js
const TURN_PREFIX_SUMMARIZATION_PROMPT = `The messages above are earlier context from an ongoing conversation. Later messages are stored separately and do not need to be reconstructed.

Create a concise checkpoint of the user's request and the progress shown above.
```

…closing with `Only summarize information explicitly present above. Do not infer or recreate later messages.`
Framing changed from `` `<conversation>\n${conversationText}\n</conversation>\n\n${TURN_PREFIX_SUMMARIZATION_PROMPT}` ``
to `` `# Conversation\n${conversationText}\n\n# Instructions\n${TURN_PREFIX_SUMMARIZATION_PROMPT}` ``,
and NEW adds an `Additional focus: ${customInstructions}` line.

**D.2.7 `serializeConversation` — CHANGED** (S). NEW
`v1.4.0/pi-coding-agent/dist/core/compaction/utils.js` drops thinking blocks:

```js
 * Thinking is omitted. Providers return summaries of the real reasoning, and
 * replayed thinking is often not part of the model's live context …
```

(OLD pushed `[Assistant thinking]: …` lines.)

**D.2.8 Overflow detection — CHANGED** (M). `v0.85.1/.../pi-ai/dist/utils/overflow.js` →
`v1.4.0/pi-ai/dist/utils/overflow.js`: `/prompt is too long/i` → `/prompt (?:is )?too long/i`,
`/prompt exceeds max length/i` added, Cerebras bodyless pattern split out, and a new
`/^(?:[\w -]+ API error \(413\):|413(?:\s|:|$))/i`.

### D.3 Tool dispatch order — **UNCHANGED** (S)

`v0.85.1/.../pi-agent-core/dist/agent-loop.js:282-292` ≡
`v1.4.0/pi-agent-core/dist/agent-loop.js:369-379`:

```js
async function executeToolCalls(currentContext, assistantMessage, config, signal, emit) {
    const toolCalls = assistantMessage.content.filter((c) => c.type === "toolCall");
    const hasSequentialToolCall = toolCalls.some((tc) => currentContext.tools?.find((t) => t.name === tc.name)?.executionMode === "sequential");
    if (config.toolExecution === "sequential" || hasSequentialToolCall) {
        return executeToolCallsSequential(currentContext, assistantMessage, toolCalls, config, signal, emit);
    }
    return executeToolCallsParallel(currentContext, assistantMessage, toolCalls, config, signal, emit);
}
```

Parallel by default in both; results are re-ordered to the assistant message's tool-call array in
both. **Order unchanged.**

**Result semantics CHANGED** (M): NEW `v1.4.0/pi-agent-core/dist/agent-loop.js:574-603` measures
`const durationMs = elapsed();` and returns `{ result, isError: result.isError === true, durationMs }`;
`AgentTool` gained `outputSchema`, and `AgentToolResult` gained `structuredContent` and `isError`.

### D.4 Abort texts — **UNCHANGED** (S)

Identical literals in both versions: `"Operation aborted"`, `"Request aborted"`,
`"Request was aborted"`, `"Aborted"`, `"Aborted."`, `"Command aborted"`,
`"Compaction cancelled"`, `"Auto-compaction cancelled"`, `"Branch summarization cancelled"`,
`"Retry cancelled"`, and the TUI string
`` `Aborted after ${retryAttempt} retry attempt${retryAttempt > 1 ? "s" : ""}` ``.
`v0.85.1/.../pi-ai/dist/utils/abort.js` and `v1.4.0/pi-ai/dist/utils/abort.js` are byte-identical.
NEW-only additions (new subsystems): `"Bug report cancelled"`, `"Sign-in cancelled"`.

### D.5 Loop hooks — **CHANGED** (M)

`shouldStopAfterTurn` was removed; `finishTurn` replaces it
(`v1.4.0/pi-agent-core/dist/types.d.ts:225`: `finishTurn?: FinishTurn;`). CHANGELOG 0.87.0:
*"Removed the inherited `shouldStopAfterTurn` agent option. Use `finishTurn` and return
`{ action: "end" }` instead."* NEW also adds `prepareRequest` (called immediately before every
conversational provider request) and `AgentTurnDecision`.

`agent_settled` gained an `aborted` flag
(`v1.4.0/.../core/agent-session.js:689-690`: `this._emit({ type: "agent_settled", aborted });`;
OLD `v0.85.1/.../core/agent-session.js:351`: `this._emit({ type: "agent_settled" });`).

---

## E. Session file format and session lifecycle

### E.1 Entry `type` values — **CHANGED** (M)

`v0.85.1/pi-coding-agent/dist/core/session-manager.js` → `v1.4.0/.../session-manager.js`

| `type` string | OLD line | NEW line | verdict |
|---|---|---|---|
| `"session"` (header) | 652, 1129, 1289 | 698, 1243, 1399 | UNCHANGED |
| `"message"` | 783 | 829 | UNCHANGED |
| `"thinking_level_change"` | 795 | 841 | UNCHANGED |
| `"model_change"` | 807 | 853 | UNCHANGED |
| `"compaction"` | 820 | 885 | UNCHANGED |
| `"custom"` | 837 | 903 | UNCHANGED |
| `"session_info"` | 851 | 917 | UNCHANGED |
| `"custom_message"` | 883 | 949 | UNCHANGED |
| `"label"` | 935, 1151, 1186 | 1039, 1265, 1296 | UNCHANGED |
| `"branch_summary"` | 1075 | 1187 | UNCHANGED |
| `"usage"` | — | 866 | **ADDED** |
| `"context_edit"` | — | 989 | **ADDED** |

New `UsageEntry` (`v1.4.0/.../core/session-manager.d.ts:36-45`):

```ts
export interface UsageEntry extends SessionEntryBase {
    type: "usage";
    /** Arbitrary usage category, such as "cache_warm". */
    kind: string;
    provider: string;
    model: string;
    usage: Usage;
    /** Optional human-readable qualifier for usage notices. */
    note?: string;
}
```

New `ContextEditEntry` (`v1.4.0/.../core/session-manager.d.ts:116-127`):

```ts
export interface ContextEditEntry extends SessionEntryBase {
    type: "context_edit";
    targetId: string;
    /** Null omits the target from model context. A value replaces only its content. */
    replacement: {
        content: ContextEditableContent;
    } | null;
}
```

### E.2 `version` field and migrations — **UNCHANGED** (S)

`CURRENT_SESSION_VERSION = 3` in both (`session-manager.js:11`). The migration block
(`session-manager.js:31-89`) is byte-identical:

```js
function migrateToCurrentVersion(entries) {
    const header = entries.find((e) => e.type === "session");
    const version = header?.version ?? 1;
    if (version >= CURRENT_SESSION_VERSION)
        return false;
    if (version < 2)
        migrateV1ToV2(entries);
    if (version < 3)
        migrateV2ToV3(entries);
    return true;
}
```

`migrateV1ToV2`, `migrateV2ToV3`, `migrateToCurrentVersion`, `migrateSessionEntries` — all unchanged.
**No v3→v4 migration was added**: the new fields are forward-compatible.

### E.3 Location and naming — **CHANGED** (S)

OLD `v0.85.1/pi-coding-agent/docs/session-format.md`:

```
~/.pi/agent/sessions/--<path>--/<timestamp>_<uuid>.jsonl
```

NEW `v1.4.0/pi-coding-agent/docs/session-format.md`:

```
~/.pi/agent/sessions/--<path>--/<timestamp>_<session-id>.jsonl
```

NEW adds: *"By default, `<session-id>` is a UUID. Callers can supply a custom ID through the SDK or
`--session-id`. For `<path>`, Pi removes the leading path separator and replaces `/`, `\`, and `:` with `-`."*

The path encoder is UNCHANGED (`session-manager.js:240-253` OLD ≡ `:288-301` NEW) and the file-name
pattern is UNCHANGED (`` `${fileTimestamp}_${sessionId}.jsonl` `` in all three writers).

**CHANGED:** the session file is now written after a *user* message too, not only after an
assistant message (`v1.4.0/.../session-manager.js:786-812`):

```js
    _hasConversation() { return this.fileEntries.some((e) => e.type === "message" && (e.message.role === "user" || e.message.role === "assistant")); }
```

### E.4 Changed entry payloads — **CHANGED** (L)

* `compaction` gains `systemMessage` (`v1.4.0/.../session-manager.d.ts:54-57`:
  `/** Complete prompt and tool state at this compaction boundary. */ systemMessage?: SystemMessage;`),
  written at `v1.4.0/.../session-manager.js:885-896`:

```js
            ...(systemMessage ? { systemMessage: { ...systemMessage, timestamp: new Date(timestamp).getTime() } } : {}),
```

* `firstKeptEntryId` semantics changed: OLD `firstKeptEntryId: string` → NEW
  `firstKeptEntryId: firstKeptEntryId ?? id` (a retain-none compaction stores its own id);
  the signature is `appendCompaction(summary, firstKeptEntryId: string | null, …)`.

### E.5 Resume / continue / fork / session-id — **UNCHANGED** flags, minor text change (S)

CLI help identical in both (`v0.85.1/.../cli/args.js:276-283` ≡ `v1.4.0/.../cli/args.js:301-308`):

```
--continue, -c                 Continue previous session
--resume, -r                   Select a session to resume
--session <path|id>            Use specific session file or partial UUID
--session-id <id>              Use exact project session ID, creating it if missing
--fork <path|id>               Fork specific session file or partial UUID into a new session
--session-dir <dir>            Directory for session storage and lookup
--no-session                   Don't save session (ephemeral)
```

User-visible messages identical in both `dist/main.js` unless noted:

* `No session found matching '${resolved.arg}'`
* `Session already exists with id '${parsed.sessionId}'`
* `Session found in different project: ${resolved.cwd}`
* `Fork this session into current directory?`
* `Aborted.` · `No session selected`
* `Warning: No project session found with id '${parsed.sessionId}'; creating a new session with that id.`
* `Error: --fork cannot be combined with ${…}` · `Error: --session-id cannot be combined with ${…}`
* `Resumed session` · `Resume cancelled` · `Resumed session in current cwd` · `Failed to resume session`
* `Forked to new session` · `Failed to fork session` · `Cloned to new session` · `Nothing to clone yet` · `No messages to fork from`

**CHANGED (text):** `v0.85.1/.../core/agent-session-runtime.js:217`
`This session has not been saved yet. Wait for the first assistant response before cloning or forking it.`
→ `v1.4.0/.../core/agent-session-runtime.js:217`
`This session has not been saved yet. Send a message before cloning or forking it.`

**NEW (text):** `Wait for the current compaction or tree navigation to finish before navigating the session tree.`
(`v1.4.0/.../core/agent-session.js:3266`).

**CHANGED (impl):** NEW `SessionManager.findById(cwd, id, sessionDir)` reads headers only for
exact-id lookup; OLD scanned full transcripts. Session lists load progressively with an
`AbortController` and `SessionListProgress.partialSessions`.

Session-id generation UNCHANGED (`session-manager.js:12-28` both): session id = `uuidv7()`;
entry id = `randomUUID().slice(0,8)`; id regex `/^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$/`.

### E.6 `role: "system"` session message entries — **CHANGED** (L)

OLD `v0.85.1/.../pi-ai/dist/types.d.ts:347`:
`export type Message = UserMessage | AssistantMessage | ToolResultMessage;`
NEW `v1.4.0/pi-ai/dist/types.d.ts:436`:
`export type Message = SystemMessage | UserMessage | AssistantMessage | ToolResultMessage;`

Session files can now contain `{"role":"system","sections":{…},"toolsAdded":[…],"toolsRemoved":[…]}`
(see `v1.4.0/pi-coding-agent/docs/session-format.md:83-84`). `v1.4.0/.../core/messages.js` adds
`case "system":` to the `toLLMMessage` switch; `v1.4.0/.../core/session-manager.js:170-171` adds:

```js
        if (message.role === "system" && message.content == null)
            return [{ ...message, content: "" }];
```

### E.7 Docs

`docs/session-format.md` rewritten (438 → 293 lines): the legacy `retainedTail` compaction field is
removed from the documented format (NEW uses `firstKeptEntryId` + `systemMessage`), and
`buildSessionProjection()` is documented:

> `buildSessionProjection()` then applies the latest `context_edit` for each selected target. It
> returns the model-visible messages together with their source entries. Omitted targets produce no
> message; replacements retain the source entry's role and metadata while changing only content.

---

## F. CLI flags, settings.json, output modes, exit codes, TUI texts

### F.1 CLI flags — **CHANGED** (M)

`v0.85.1/pi-coding-agent/dist/cli/args.js` → `v1.4.0/pi-coding-agent/dist/cli/args.js`.

New flag `--no-mcp` (`v1.4.0/.../cli/args.js:163-165`):

```js
        else if (arg === "--no-mcp") {
            result.noMcp = true;
        }
```

`--mode` now validates instead of silently ignoring a bad value
(`v1.4.0/.../cli/args.js:41-56`):

```js
        else if (arg === "--mode") {
            const mode = args[i + 1];
            if (mode === undefined || mode.startsWith("-")) {
                result.diagnostics.push({ type: "error", message: "--mode requires text, json, or rpc" });
                continue;
            }
            i++;
            if (mode !== "text" && mode !== "json" && mode !== "rpc") {
                result.diagnostics.push({
                    type: "error",
                    message: `Invalid mode "${mode}". Valid values: text, json, rpc`,
                });
                continue;
            }
            result.mode = mode;
```

`--tools` now validates the list and supports `+name`/`-name` modifiers
(`v1.4.0/.../cli/args.js:114-126`):

```js
        else if ((arg === "--tools" || arg === "-t") && i + 1 < args.length) {
            const tools = args[++i]
                .split(",")
                .map((s) => s.trim())
                .filter((name) => name.length > 0);
            const error = getToolListError(tools);
            if (error) {
                result.diagnostics.push({ type: "error", message: `${arg}: ${error}` });
            }
            else {
                result.tools = tools;
            }
        }
```

Help text changes (verbatim from `v1.4.0/pi-coding-agent/dist/cli/args.js:310-320`):

```
  --tools, -t <tools>            Comma-separated allowlist of tool names or patterns (*) to enable
                                 Keeps MCP tools unless an entry starts with mcp__
                                 Only +name/-name entries add to or remove from the defaults
  --exclude-tools, -xt <tools>   Comma-separated denylist of tool names or patterns (*) to disable
                                 Applies to all tools, MCP tools included
```

and (`:318-320`):

```
  --extension, -e <path>         Load an extension file or builtin:<name> (can be used multiple times)
  --no-extensions, -ne           Disable extension discovery and built-in extensions (explicit -e paths still work)
  --no-mcp                       Disable built-in MCP support: no servers connect and no MCP tools
```

and the TUI mode default (`v1.4.0/.../cli/args.js:333`):

```
  --tui-mode <mode>              TUI mode: fullscreen (default) or regular
```

(OLD `v0.85.1/.../cli/args.js:305`: `--tui-mode <mode>              TUI mode: regular (default) or fullscreen`).

New examples (`v1.4.0/.../cli/args.js:398-402`):

```
  # Add codemode to the default tools
  ${APP_NAME} --tools +codemode

  # Codemode with only the tools of one MCP server
  ${APP_NAME} --tools read,bash,codemode,'mcp__radius__*'
```

`--models` now drops empty patterns (`v1.4.0/.../cli/args.js:102-106`); `META_API_KEY` was added to
the env-var help (`v1.4.0/.../cli/args.js:440`); a new `pi mcp <command>` subcommand is documented.

### F.2 settings.json keys and defaults — **CHANGED** (M)

NEW file `v1.4.0/pi-coding-agent/dist/core/settings-defaults.js` (no OLD counterpart — OLD had inline
`??` fallbacks). Verbatim:

```js
export const SETTINGS_DEFAULTS = {
    transport: "auto",
    sessionShareDestination: "auto",
    steeringMode: "one-at-a-time",
    followUpMode: "one-at-a-time",
    compaction: { enabled: true, reserveTokens: 16384, keepRecentTokens: 20000 },
    branchSummary: { reserveTokens: 16384, skipPrompt: false },
    retry: {
        enabled: true, maxRetries: 3, baseDelayMs: 2000,
        maxAgentDelayMs: DEFAULT_MAX_AGENT_RETRY_DELAY_MS,
        provider: { maxRetryDelayMs: 60000 },
    },
    hideThinkingBlock: false,
    showCacheMissNotices: false,
    quietStartup: false,
    defaultProjectTrust: "ask",
    collapseChangelog: false,
    enableInstallTelemetry: true,
    enableAnalytics: false,
    enableSkillCommands: true,
    terminal: { showImages: true, imageWidthCells: 60, clearOnShrink: false, showTerminalProgress: false },
    images: { autoResize: true, blockImages: false },
    doubleEscapeAction: "tree",
    treeFilterMode: "default",
    editorPaddingX: 0,
    outputPad: 1,
    autocompleteMaxVisible: 5,
    markdown: { codeBlockIndent: "  ", mermaid: "streaming" },
    warnings: { anthropicExtraUsage: true },
    codemode: { mode: "on", inlineBudget: 3000 },
    cacheWarming: "streaming",
    tuiMode: "fullscreen",
    fullscreenExitOutput: "transcript",
    fullscreenScrollbar: "auto",
    fullscreenCopyOnSelect: true,
    fullscreenWheelScrollLines: "auto",
};
```

Defaults that actually changed vs v0.85.1:

| key | OLD default | NEW default | status |
|---|---|---|---|
| `tuiMode` | `"regular"` (`v0.85.1/.../settings-manager.js:858-860`: `this.settings.tuiMode === "fullscreen" ? "fullscreen" : "regular"`) | `"fullscreen"` (`v1.4.0/.../settings-manager.js:987-989`: `this.settings.tuiMode === "regular" ? "regular" : SETTINGS_DEFAULTS.tuiMode`) | **CHANGED** |
| `quietStartup` | `false` | `false`, but `true` or the new `"header"` are accepted (`v1.4.0/.../settings-manager.js:769-773`) | **CHANGED (value set)** |
| `retry.maxAgentDelayMs` | — | `60000` | **NEW** |
| `sessionShareDestination` | — | `"auto"` (new getter/setter, `v1.4.0/.../settings-manager.js:621-630`) | **NEW** |
| `cacheWarming` | — | `"streaming"` (global-only, `v1.4.0/.../settings-manager.js:714-721`) | **NEW** |
| `codemode.mode`, `codemode.inlineBudget` | — | `"on"`, `3000` | **NEW** |
| `fullscreenWheelScrollLines` | — | `"auto"` | **NEW** |
| `deviceId` | — | generated UUID on first use (`getOrCreateDeviceId`, `v1.4.0/.../settings-manager.js:840-850`) | **NEW** |
| `compaction.modelOverrides` | — | none | **NEW** |
| `defaultTools` | plain list only | plain list **or** only `+name`/`-name` entries | **CHANGED** |
| everything else in the table | — | — | UNCHANGED |

New `defaultTools` semantics (`v1.4.0/pi-coding-agent/dist/core/settings-manager.js:34-96`):

```js
/** Tools enabled at startup when `defaultTools` does not change them. */
export const DEFAULT_TOOL_NAMES = ["read", "bash", "edit", "write"];
```

```js
export function getToolListError(entries) {
    const modifiers = entries.filter(isToolModifier);
    if (modifiers.length === 0)
        return undefined;
    if (modifiers.length < entries.length)
        return "tool names cannot be mixed with +name or -name entries";
    const pattern = modifiers.find((entry) => entry.includes("*"));
    if (pattern)
        return `+name and -name entries take exact tool names, not patterns: ${pattern}`;
    return undefined;
}
```

```js
function resolveDefaultTools(entries) {
    const plain = entries.filter((entry) => !isToolModifier(entry));
    return applyToolModifiers(plain.length > 0 || entries.length === 0 ? plain : DEFAULT_TOOL_NAMES, entries);
}
```

`v1.4.0/pi-coding-agent/docs/settings.md` documents it:

> `defaultTools` … A list of only `+name` and `-name` entries changes the inherited selection instead of replacing it. […] This replaces `bash` with `powershell` and enables `grep`: `["-bash", "+powershell", "+grep"]`.

Also NEW publishes JSON Schemas (`v1.4.0/pi-coding-agent/dist/core/settings-schema.js`, new) and
supports `"$schema": "https://pi.dev/schemas/settings.schema.json"`.

### F.3 print / json / rpc output and exit codes — **CHANGED** (S)

* **print mode** (`v0.85.1/.../modes/print-mode.js` → `v1.4.0/.../modes/print-mode.js`): a truncated
  response now prints a warning to stderr and exits 1 (NEW `:125-128`):
```js
                    if (assistantMsg.stopReason === "length") {
                        console.error("Response was truncated: the model reached its output token limit.");
                        exitCode = 1;
                    }
```

* **json mode**: `v0.85.1/.../modes/json-event.js` and `v1.4.0/.../modes/json-event.js` are
  **identical**. But `agent_settled` now carries `aborted` (see D.5).
* **rpc mode** (`v0.85.1/.../modes/rpc/rpc-mode.js` → `v1.4.0/.../modes/rpc/rpc-mode.js`): the
  `prompt` / `steer` / `follow_up` responses now include a `disposition`:

```js
-                    preflightResult: (didSucceed) => {
-                        if (didSucceed) {
-                            preflightSucceeded = true;
-                            output(success(id, "prompt"));
-                        }
+                    preflightResult: (disposition) => {
+                        preflightSucceeded = true;
+                        output(success(id, "prompt", { disposition }));
                     },
```

### F.4 Slash commands — **CHANGED** (S)

`v0.85.1/.../core/slash-commands.js` → `v1.4.0/.../core/slash-commands.js`:

```diff
-    { name: "share", description: "Share session as a secret GitHub gist" },
+    { name: "share", description: "Share session via a Radius artifact or a GitHub gist" },
+    { name: "bug", description: "Report a bug to the Pi developers", argumentHint: "<description>" },
```

`/mcp` is added by the built-in MCP extension, not by this static list.

### F.5 Notable TUI texts — mostly **UNCHANGED** (S)

Abort/cancel strings are identical (see D.4). NEW-only strings come from new subsystems:
`"Bug report cancelled"`, `"Bug report summary was cancelled"`, `"Sign-in cancelled"`,
`"Execution aborted"`, and the MCP warning
`MCP tools are only reachable from the codemode or tool_search tool, but neither is active${reason}; they cannot be called.`

Tool timing text is unchanged in meaning but the source moved
(`v1.4.0/.../core/tools/render-utils.js`, new `formatToolDuration` / `toolTimerText`):

```js
export function formatToolDuration(ms) {
    const seconds = ms / 1000;
    if (seconds < 60)
        return `${seconds.toFixed(1)}s`;
    const totalSeconds = Math.floor(seconds);
    const minutes = Math.floor(totalSeconds / 60);
    const remainder = totalSeconds % 60;
    if (minutes < 60)
        return `${minutes}m ${remainder}s`;
    return `${Math.floor(minutes / 60)}h ${minutes % 60}m ${remainder}s`;
}
```

with `Took ${formatToolDuration(context.durationMs)}` / `Elapsed ${…}`.

---

## G. MCP and codemode

### G.0 Baseline — **NEW IN v1.4.0** (L)

v0.85.1 has **no MCP client and no codemode at all**. Probes:

* `ls v0.85.1/` → only `pi-coding-agent` (no `pi-mcp`, `pi-codemode`).
* `ls v0.85.1/pi-coding-agent/dist/extensions/` → `index.d.ts index.js llama/` — no `mcp/`,
  `codemode/`, `tool-search/`.
* `grep -ril "codemode" v0.85.1/pi-coding-agent/dist/` → **0 hits**.
* `grep -rn 'exposure\|prepareLoadout\|reachesTools\|outputSchema\|structuredContent'
  v0.85.1/.../dist/core/` → **0 hits**.

The feature first shipped in **0.99.0** (`v1.4.0/pi-coding-agent/CHANGELOG.md:428`).

### G.1 MCP

**Tool naming** — `v1.4.0/pi-coding-agent/dist/extensions/mcp/tools.js:45-50`:

```js
export function createMcpToolName(server, tool, isTaken = () => false) {
    const name = `mcp__${server}__${tool}`.replace(/[^A-Za-z0-9_]/g, "_");
    if (name.length <= MAX_TOOL_NAME_LENGTH && !isTaken(name))
        return name;
    const hash = createHash("sha256").update(`${server}\0${tool}`).digest("hex").slice(0, 8);
    return `${name.slice(0, MAX_TOOL_NAME_LENGTH - hash.length - 1)}_${hash}`;
}
```

Pattern `mcp__<server>__<tool>`; 64-char cap; non-`[A-Za-z0-9_]` → `_`; collisions get an 8-hex
SHA-256 suffix. Namespace: `mcp__<server>` with `-` → `_`
(`v1.4.0/pi-coding-agent/dist/core/mcp-servers.js:51-53`).

**Description injected** — `v1.4.0/.../mcp/tools.js:248`:
```js
        description: tool.description?.trim() || title || `MCP tool ${tool.name} from server ${server}`,
```

Label is `${server}/${tool.name}`. MCP `annotations`
(`readOnlyHint`/`destructiveHint`/`idempotentHint`/`openWorldHint`) pass through.

**Schema handling — plain JSON Schema, not TypeBox.** `v1.4.0/.../mcp/tools.js:222-227`:

```js
function toParameters(schema) {
    return {
        ...schema,
        type: schema.type ?? "object",
        ...(schema.properties === undefined ? { properties: {} } : {}),
    };
}
```

Every MCP tool declares a `CallToolResult` output schema (`v1.4.0/.../mcp/tools.js:115-131`):

```js
export function createMcpResultSchema(structuredContentSchema) {
    return {
        type: "object",
        properties: {
            content: { type: "array", items: CONTENT_BLOCK_SCHEMA },
            structuredContent: structuredContentSchema ? relocateSchema(structuredContentSchema, "#/properties/structuredContent") : {},
            isError: { type: "boolean" },
        },
        required: ["content"],
        additionalProperties: true,
    };
}
```

**Result / error text** — `v1.4.0/.../mcp/tools.js:207, 150`:

```js
        converted.push({ type: "text", text: `MCP tool ${server}/${tool} returned an error` });
```

```js
        const text = `Warning: truncated output (original token count: ${tokens})\nTotal output lines: ${truncation.totalLines}\n\n${truncation.content}\n\n${where}`;
```

with `where = "[Full output: <path> (read it with offset/limit)]"`, `MCP_OUTPUT_MAX_BYTES = 20 * 1024`,
and the middle-cut marker `…N chars truncated…` (from `truncateMiddle`, see B.5).

**Exposure modes and default** — `v1.4.0/pi-coding-agent/dist/extensions/mcp/index.js:9-16`:

```
 * registered as `mcp__<server>__<tool>`. By default (`"exposure": "codemode"`) the tools are only
 * callable from codemode scripts, which keeps MCP tools out of the model's tool declarations and
 * the codemode description: scripts find the tools with `searchTools()` and the server instructions
 * with `describeNamespace()`. The codemode tool is activated for that unless `autoEnableCodemode` is
 * false. `"deferred"` declares the tools to the model once the `tool_search` tool loads them, and
 * activates `tool_search` instead of codemode.
 * `"exposure": "direct"` declares them to the model right away, and `"hidden"` makes them
 * unreachable. `toolExposure` overrides the exposure of single tools.
```

**Config / CLI** — `~/.pi/agent/mcp.json` (global) and `<cwd>/.pi/mcp.json` (project);
keys `mcpServers` (`command`/`args`/`env`/`cwd` for stdio; `url`/`headers`/`oauth`/`auth` for HTTP;
plus `type`, `enabled`, `exposure`, `toolExposure`, `description`, `timeout`), top-level
`autoEnableCodemode` (default true). Tokens `~/.pi/agent/mcp-auth.json`; log `~/.pi/agent/mcp.log`.
CLI: `pi mcp add|remove|list|login|logout` (`v1.4.0/.../extensions/mcp/cli.js`), plus `--no-mcp` and
`--tools`/`--exclude-tools` with `mcp__*` patterns. In-session: `/mcp`.

**Resources** — `list_mcp_resources`, `list_mcp_resource_templates`, `read_mcp_resource`
(names in `v1.4.0/.../core/mcp-servers.js:26-30`).

**The system-prompt block about MCP** is NOT in `dist/core/system-prompt.js`; it is built by the MCP
extension and injected as a `mcp_servers` section
(`v1.4.0/pi-coding-agent/dist/extensions/mcp/index.js:85-92`):

```js
    let intro = "MCP servers whose tools are not declared to you.";
    if (reaches.has("codemode"))
        intro += " Call the tools of `codemode` servers from codemode scripts.";
    if (reaches.has("tool_search"))
        intro += " Load the tools of `tool_search` servers with `tool_search`.";
```

Per-server lines `- mcp__<server> (codemode|tool_search): <one-line summary>`, capped at 250 chars
per server / 4096 total, rendered as `<mcp_servers>…</mcp_servers>`.

**Port effort: L** (new package `pi-mcp`, a new tool-exposure model, OAuth, TUI manager).

### G.2 Codemode — **NEW IN v1.4.0** (L)

Tool name `codemode` (`v1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js:32`).

Schema (`tool.js:37-40`):

```js
export const codemodeSchema = Type.Object({
    code: Type.String({
        description: "Raw JavaScript source.",
    }),
});
```

Model-facing description intro (`tool.js:49-51`):

```js
const DESCRIPTION_INTRO = `Run JavaScript that calls other tools. The input is raw JavaScript (not JSON, no code fence), run as an async function body in a QuickJS sandbox: top-level \`await\` and \`return\` work. No Node, file system, network, or timers.
- \`await tools.<name>({ ...args })\` resolves to a string, or an object if the tool's declaration says so, and rejects with an Error on failure. A tool whose declaration returns an object resolves on failure too when it returned that object; check its fields. Calls still running when the script ends are cancelled.
- Optional first line: \`// @options: {"max_output_tokens": 10000, "timeout_ms": 60000}\``;
```

followed by a `Globals:` block and a `Nested tools:` section, budgeted by
`codemode.inlineBudget` (default 3000 estimated tokens, `CHARS_PER_TOKEN = 4`).

How the model uses it (`v1.4.0/.../codemode/tool.js:1-27`): a QuickJS/WASM sandbox
(`v1.4.0/pi-codemode/dist/runtime/vm.js`, `quickjs-wasi@3.6.2`), globals `tools.<name>(args)`,
`ALL_TOOLS`, `searchTools(query,{limit?,namespace?})`, `describeTool(name)`,
`describeNamespace(name)`, `text()`, `image()`, `console.*`, `exit()`, `store()`/`load()`,
`models.*` (classifiers / image generation). Results start with `Script completed` or
`Script failed`; multi-text items are prefixed `==> text N/M <==`; failures append `Script error:`.

Enabling: built-in extension `codemode` (`v1.4.0/.../extensions/index.js:5-12`,
`replaceable: true`), registered **inactive**; enabled by `settings.json` `defaultTools: ["+codemode"]`,
by `pi --tools +codemode`, or automatically by MCP for `codemode`-exposure servers
(unless `"autoEnableCodemode": false`).

`codemode.mode` (`"on"` | `"only"`) decides whether declared tools stay visible to the model
(`v1.4.0/.../codemode/tool.js:196-241`, `prepareCodemodeLoadout`).

**Port effort: L.**

### G.3 tool_search — **NEW IN v1.4.0** (S/M)

`v1.4.0/pi-coding-agent/dist/extensions/tool-search/tool.js:131-134`:

```js
export const toolSearchSchema = Type.Object({
    query: Type.String({ description: "Search query for deferred tools." }),
    limit: Type.Optional(Type.Number({ description: `Maximum number of tools to return. Defaults to ${DEFAULT_TOOL_SEARCH_LIMIT}.` })),
});
```

`DEFAULT_TOOL_SEARCH_LIMIT = 8`. Description (`tool.js:159`):

```js
export const TOOL_SEARCH_DESCRIPTION = `# Tool discovery\n\nSearches over deferred tool metadata with BM25 and exposes matching tools for the next model call.\n\nSome of the tools, such as tools of MCP servers, may not have been provided to you upfront, and you should use this tool (\`${TOOL_SEARCH_TOOL_NAME}\`) to search for the required tools. For MCP tool discovery, always use \`${TOOL_SEARCH_TOOL_NAME}\`.`;
```

It searches tools with `codemode`/`deferred` exposure and **activates** the matches so they are
declared on the next model call (`exposure: "model-only"`, `reachesTools: () => "all"`).

---

## H. Port-effort summary

| Area | Item | Verdict | Effort |
|---|---|---|---|
| A | Structured, sectioned system prompt (`sections`, `toolsAdded`, `toolsRemoved`) | CHANGED | **L** |
| A | Default prompt text: `Available tools:`/`Guidelines:` → `<tools>`/`<rules>`; docs list += MCP/codemode | CHANGED | M |
| A | Context files, skills, prompt templates | mostly UNCHANGED | S |
| A | `--system-prompt` / `--append-system-prompt` | flags UNCHANGED, placement CHANGED | S |
| B | read/bash/edit/write/grep/find/ls/powershell names, descriptions, schemas | **UNCHANGED** | S |
| B | `bash` error-as-result + structured output + signal exit codes | CHANGED | M |
| B | `read` outputSchema + model-aware image resize | CHANGED | M |
| B | `grep --no-config` | CHANGED | S |
| B | `truncateMiddle`, `readFullOutput` | CHANGED | S |
| B | codemode / tool_search / MCP tools | NEW | L |
| C | `Context` → `TranscriptContext`, `SystemMessage` in the union | CHANGED | **L** |
| C | openai-completions | CHANGED (compat defaults, transcript system msgs) | M |
| C | openai-responses | CHANGED (configuration_update, cache omission) | L |
| C | anthropic-messages | CHANGED (tool_addition/removal, cache breakpoint, thinking) | L |
| C | google genai/vertex | CHANGED (thinking level detection) | M |
| C | mistral, bedrock, codex, azure, pi-messages | CHANGED / small | M / S |
| C | new classifier APIs & providers | NEW | L |
| D | retry: `retry.maxAgentDelayMs` + `retryDelayMs()` | CHANGED | S |
| D | retry: retryable/non-retryable pattern tables | CHANGED | M |
| D | retry user-visible text | UNCHANGED | S |
| D | compaction trigger, summary wrapper, summarization prompt | UNCHANGED | S |
| D | compaction cut point (projection) | CHANGED | L |
| D | summary max-token cap removed | CHANGED | M |
| D | turn-prefix prompt rewrite | CHANGED | S |
| D | `serializeConversation` drops thinking | CHANGED | S |
| D | tool dispatch order | UNCHANGED | S |
| D | abort texts | UNCHANGED | S |
| D | `finishTurn` / `prepareRequest` replace `shouldStopAfterTurn` | CHANGED | M |
| E | session entry types `usage`, `context_edit` | NEW | M |
| E | session `version` + migrations | UNCHANGED | S |
| E | compaction `systemMessage`, `firstKeptEntryId` semantics | CHANGED | L |
| E | `role:"system"` session messages | CHANGED | L |
| E | resume/continue/fork CLI flags and messages | UNCHANGED (one text change) | S |
| F | `--no-mcp`, `--tools` validation/`+name`/`-name`/`*`, `--mode` validation | CHANGED | M |
| F | settings defaults (`tuiMode` → fullscreen, new keys) | CHANGED | M |
| F | print-mode truncation exit code 1 + stderr warning | CHANGED | S |
| F | rpc `disposition` payload | CHANGED | S |
| F | slash commands `/share` text, `/bug` | CHANGED | S |
| G | MCP client, config, OAuth, `/mcp`, `mcp_servers` section | NEW | **L** |
| G | codemode (QuickJS sandbox, nested tool calls) | NEW | **L** |
| G | tool_search (BM25) | NEW | S/M |

### Suggested port order

1. **Session/message model** (E) — add `SystemMessage` with `sections`/`toolsAdded`/`toolsRemoved`,
   the `usage`/`context_edit` entries, and the compaction `systemMessage` checkpoint.
2. **System prompt builder** (A) — section-based assembly and the section renderer.
3. **pi-ai transcript layer** (C.1) — `normalizeContext`, `getCurrentSystemMessage`,
   `getCurrentTools`, `collapseSystemMessages`, then adapt each provider adapter.
4. **Tool pipeline** (B) — `exposure`, `outputSchema`/`structuredContent`, `isError`, `reachesTools`,
   `prepareLoadout`.
5. **Retry/compaction** (D) — `retryDelayMs` + `maxAgentDelayMs`, the new pattern tables, the
   projection-based cut point, summary-without-cap.
6. **CLI/settings** (F) — `+name`/`-name`/`*` tool selection, `defaultTools`, the new settings keys,
   `--no-mcp`, the print-mode exit code.
7. **MCP + codemode** (G) — last, since they depend on 3–6.

---

## Appendix: how the numbers above were obtained

Representative commands (read-only) used for this audit:

```
diff -ru v0.85.1/pi-coding-agent/dist/core/tools v1.4.0/pi-coding-agent/dist/core/tools
diff -u  v0.85.1/pi-coding-agent/dist/core/system-prompt.js v1.4.0/pi-coding-agent/dist/core/system-prompt.js
diff -u  v0.85.1/pi-coding-agent/dist/core/settings-manager.js v1.4.0/pi-coding-agent/dist/core/settings-manager.js
diff -u  v0.85.1/pi-coding-agent/node_modules/@earendil-works/pi-ai/dist/utils/retry.js v1.4.0/pi-ai/dist/utils/retry.js
diff -u  v0.85.1/pi-coding-agent/docs/session-format.md v1.4.0/pi-coding-agent/docs/session-format.md
grep -n '^## ' v1.4.0/pi-coding-agent/CHANGELOG.md        # version boundaries
grep -rn 'mcp__' v1.4.0/pi-coding-agent/dist/              # MCP naming
```

UNKNOWN items explicitly recorded above: Google explicit context caching (no cache field in either
adapter), whether the v1.4.0 runtime still *reads* the legacy `retainedTail` compaction field, the
exact producer of the `pi.virtual-model-state` custom entry, and whether out-of-tree consumers rely
on the removed `pi-agent-core/dist/harness/**` session-entry union.
