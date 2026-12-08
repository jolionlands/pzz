# Extension registry oracle (X1a, oracle only)

An independently executable oracle for the **actual Pi 0.85.1** extension
registry: the loader, the extension runner, the `AgentSession` tool registry, the
active-tool selection and the tool-dependent part of the system prompt.

It observes Pi; it does not model Pi. No rule of the registry, the selection or
the prompt is re-implemented here: every value in the output is read back from
the real Pi objects after a real method ran. **No expected value is authored
anywhere in this directory** - the reference is captured from a real run.

It is the oracle-only half of X1a. There is no Zig module here yet: the
contract is established by execution first.

## Execution state

**No reference has been accepted. The matrix is 28 cases and it is not clean
evidence.**

| Round | Source | Result |
| --- | --- | --- |
| r2 | `449b3cb`, manifest `e28152fa10594a38d651847decb5fe76468584cd9c978d3a4b93ca825e445fd5` (root artifact `x1-registry-oracle-r2-20261026/capture-output`) | exit 2, invalid: 8 loader OK, 20 session FATAL. The fatal was a permission-denied ancestor walk in the pinned package manager (`package-manager.js` `findGitRepoRoot` → `collectAncestorAgentsSkillDirs` → `DefaultPackageManager.addAutoDiscoveredResources` → `resolve` → `DefaultResourceLoader.reload`), because the walk left the output directory. |
| r3 | `27a710b0` (root: native Buildbox, Node 25.9.0 pinned, unchanged permission set, source matched the manifest exactly) | exit 2, invalid: 8 loader OK, 20 session FATAL. **The `.git` markers worked**: the package-manager git-root walk no longer fails. The new fatal is a different ancestor walk: `ERR_ACCESS_DENIED` on `\\?\C:\pz\oracle-runs\AGENTS.override.md` at `existsSync` → `loadContextFileFromDir` (`resource-loader.js:36`) → `loadProjectContextFiles` (`resource-loader.js:96`) → `DefaultResourceLoader.reload` (`resource-loader.js:374`). |

A run in that state is invalid: its output must not be captured as a reference.

## What it runs

| Layer | Real Pi code used | How |
| --- | --- | --- |
| A | `dist/core/extensions/loader.js` `createExtensionRuntime`, `loadExtensions` | the real loader imports the fixture modules and calls the real factories |
| A | `dist/core/extensions/runner.js` `ExtensionRunner`, `bindCore`, `getAllRegisteredTools` | the real runner; `bindCore` receives observational stubs for the session service |
| B | `dist/core/agent-session.js` `AgentSession.setActiveToolsByName`, `_refreshToolRegistry`, `getActiveToolNames`, `getAllTools` | a real `AgentSession`, built by the real `createAgentSession` |
| B | `dist/core/resource-loader.js` `DefaultResourceLoader` | a real loader; the oracle's extension set is handed over through the loader's own `extensionsOverride` option (a function over the loaded result) |
| B | `dist/core/sdk.js` `createAgentSession` | the real SDK entry point |
| - | `dist/core/resource-loader.js` `detectExtensionConflicts` | the real conflict detection, on a real loader instance |

The only substitutions are **observational stubs for the external session
service** in layer A (`sendMessage`, `getActiveTools`, `setActiveTools`,
`refreshTools`, the context actions, the provider actions): they record the
call and return a benign value. They never emulate a registry, selection or
prompt rule. In layer B nothing is stubbed: the session service is the real
`AgentSession`.

### The extensions are real Pi extensions

`fixtures/ext-a.js`, `ext-b.js`, `ext-c.js`, `ext-d.js` and `ext-fail.js` are
ordinary Pi extension modules (`export default async function (pi) {...}`). The
real loader imports them with the real module loader and calls the real factory
with the real extension API, so `pi.registerTool` is Pi's own function. They
perform no I/O, start no process, open no socket and read no credential.

Each case gets its **own copies** of the fixture files under
`<out>/profile/cases/<case-id>/ext/`, so no factory result can survive from one
case into another.

## Running it

Node 25.9.0 and the pinned Pi 0.85.1 package are required. The permission model
is used to make the "no network, no child process, no real profile" claim
enforceable: with `--permission` and no `--allow-net`, any socket attempt fails
loudly, and the oracle never spawns a child.

```text
node --permission \
  --allow-fs-read=<pi-package-root> \
  --allow-fs-read=<this directory> \
  --allow-fs-read=<node.exe> \
  --allow-fs-read=<out-dir> \
  --allow-fs-write=<out-dir> \
  tools/ext_registry_oracle/run.mjs <pi-package-root> <out-dir>
```

The read set is exactly: the Pi package (with its own dependency tree), this
oracle directory, the Node binary and the output directory. **No `--allow-net`,
no `--allow-child-process`, no wildcard read.** If the installed Pi package
keeps its dependencies outside the package root, that path has to be listed
explicitly by the caller; the oracle never relaxes a permission, and a missing
read surfaces as a raw error (exit 2 or 4), never as a silent pass. The host's
trust, approval and policy settings are not touched.

Options:

| Option | Effect |
| --- | --- |
| `--list` | print the scenario ids and exit |
| `--only <id>` | run one scenario |
| `--check <reference.json>` | recompute and compare with a captured reference; exit 0 on an exact match, 1 otherwise |
| `--check-mutated <reference.json>` | the negative control: the pristine baseline must match first, then the mutated reference must **not** match |

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | the run finished and (with `--check`) the reference matched |
| 1 | a check mismatch, or the mutation control detected the difference |
| 2 | the run is **invalid**: a case failed, a scenario expectation did not hold, a case directory could not be materialised safely, or a budget was exhausted. Such a run **must not be captured**. |
| 3 | a pin mismatch, before any Pi module was imported |
| 4 | the pinned Pi modules could not be imported |
| 5 | a self control failed: the normalizer control, or the mutation control (the mutated reference still matched) |

### Pins

`pins.json` holds the expected digests of the exact bytes this oracle was
written against: the Node version and the Node binary digest, the Pi package
version, and the sha256 of `dist/core/extensions/loader.js`,
`dist/core/extensions/runner.js`, `dist/core/agent-session.js`,
`dist/core/resource-loader.js`, `dist/core/sdk.js`, `dist/main.js` and
`package.json`.

The pins are checked **before any Pi module is imported**; a mismatch prints
every difference and exits 3 without executing Pi. The oracle never rewrites a
pin. A pinned file is looked for at its expected relative path first; if it is
not there, the package is searched by file name, but a candidate is only
accepted when its **digest equals the pin**. A same-named file with a
different digest is reported as a problem, never selected silently.

### The synthetic profile

`HOME`, `USERPROFILE`, `APPDATA`, `LOCALAPPDATA`, `XDG_CONFIG_HOME`, `TEMP`,
`TMP`, `TZ` and `PI_CODING_AGENT_DIR` are redirected at
`<out>/profile/home` **before** the first import of Pi, because the agent dir
and the config dir are module constants computed at import time. Nothing under
a real profile is read or written, and no credential exists anywhere in the
tree.

## Output

```text
<out>/registry.json          the reference document (schema pz-ext-registry-oracle/v1)
<out>/raw/<case-id>.json     the raw observation of one case, including the complete system prompt
<out>/run.json               the run manifest: timings, argv, case count, reference sha256, invalid reasons
```

`registry.json` holds the runtime and Pi pins, the resolved Pi file paths and
digests, the normalizer control result, the exclusions, and one entry per case
with the raw observations:

* `loader`: the extension paths, the load errors, the registrations per
  extension (name, description, parameters, prompt snippet, prompt guidelines,
  source info), the runner's `getAllRegisteredTools()` view, the conflict
  diagnostics, the pre-bind and post-bind action probes, and the calls the
  session service received;
* `session`: the active names, the agent state's tool names, `getAllTools()`,
  the registry and definition key order, the prompt snippet and guideline maps,
  the **validated** prompt sections, and the outcome of every step.

Absolute paths are replaced by stable labels (`<cases>`, `<home>`, `<profile>`,
`<pi-root>`) so the document is byte-stable across machines. Nothing else is
normalised: a value that Pi produced is stored as Pi produced it, including
error messages and stacks.

### The error capture

Every captured failure keeps the whole error, not just its message: the name,
the message, the stack, the **code**, the `errno`, the `syscall`, the **path**,
the **permission** and the **resource**, plus the **cause** chain recursively.
A denied read, a missing file and a thrown Pi error are therefore
distinguishable in the record without re-running the case. This is what makes a
future boundary failure (a permission, a resource, a cause) classifiable.

### The complete prompt and the validated sections

The complete system prompt is kept in the **raw** case record
(`raw/<case-id>.json`, field `session.raw_system_prompt`); it carries the
documentation paths of the Pi package, so only the validated sections go into
the byte-compared reference:

* `prompt_tool_block`: the text between the `\nAvailable tools:\n` marker and
  the next blank line;
* `prompt_guidelines_block`: the text between the `\nGuidelines:\n` marker and
  the next blank line;
* `prompt_sections_errors`: empty when both sections were found and every line
  had the expected shape (`- name: snippet`, or `(none)` for an empty tool
  list, and `- guideline`).

A missing marker or an unexpected line is an **extraction error**, not a quiet
`null`: the scenario expectation `prompt_sections` then fails and the run is
invalid (exit 2). The oracle never claims prompt coverage it did not obtain.

### Prototype-safe normalisation

The walk builds its result objects with `Object.create(null)` and defines every
key as an own property, so a key named `__proto__` stays an own key with its
own value and cannot change the prototype of the object that carries it. A
**self control** runs before the scenarios and fails the run (exit 5) if an own
`__proto__` key, a `constructor` key, a non-ASCII key or a nested own
`__proto__` key does not survive, or if the prototype was touched. The
scenario `loader-prototype-like-tool-names` and
`session-prototype-like-tool-names` put such names through the real Pi path.

### The case directory is guarded

`materializeCase` refuses to delete anything unless the resolved case directory
is a strict descendant of the profile's cases directory: an empty id, an id
with a separator, an id that escapes the tree, or a case directory that
resolves onto the cases root itself is refused **before** the recursive delete,
and the run is invalid (exit 2).

### The project context files are switched off with Pi's own option

Pi's `DefaultResourceLoader` has a `noContextFiles` option
(`resource-loader.js:174`, used at `:372-379`):

```js
const agentsFiles = {
    agentsFiles: this.noContextFiles
        ? []
        : loadProjectContextFiles({cwd: this.cwd, agentDir: this.agentDir}),
};
```

`loadProjectContextFiles` (`:96-119`) is unconditional: it walks from the
working directory **to the filesystem root** and checks
`AGENTS.override.md`, `AGENTS.md`, `AGENTS.MD`, `CLAUDE.md` and `CLAUDE.MD` in
every ancestor (`:106-117`), and `findShadowedContextFile` (`:105`) calls
`findGitPaths` as well. `agentsFilesOverride` does not help: it is applied
*after* the walk (`:379`).

The oracle therefore passes **`noContextFiles: true`** to the real
`DefaultResourceLoader` (in the session layer and in the loader layer).

* It is Pi's own option; no behaviour of Pi is re-implemented.
* The project context files are outside the X1 scope (the registry, the active
  tools and the tool-dependent part of the prompt) and are covered separately.
* The permission set is **not** widened for them, no ancestor read is granted,
  and a denied read is never caught or suppressed.

**Consequence for the reference and for any later comparison:** the prompt is
captured with **no context files**. The tool block and the guidelines block are
unaffected (they come from the registry), but the prompt has no
`<project_context>` section. The subject is listed in the exclusions.

### Static audit of the reads reachable from `createAgentSession` and `DefaultResourceLoader.reload`

Only Pi's own options and synthetic-tree fixtures are used to contain these
reads; no permission is widened.

| # | Pinned source | Read that can leave cwd / agentDir / home / out | Contained by |
| --- | --- | --- | --- |
| A1 | `resource-loader.js:96-119` `loadProjectContextFiles` | ancestor loop to the filesystem root (`existsSync` per level, `:106-117`); `loadContextFileFromDir(resolvedAgentDir)` (`:99`); `findShadowedContextFile(resolvedCwd)` (`:105`) | `noContextFiles: true` (Pi's own option, `:174` / `:372-379`) skips the walk; the `.git` marker additionally bounds `findGitPaths` to the case cwd |
| A2 | `resource-loader.js:36-52` `loadContextFileFromDir` | reads the five context file names in the given directory | A1 (never called with `noContextFiles`) |
| A3 | `resource-loader.js:105` → `footer-data-provider.js` `findGitPaths` (**not in the pinned bundle**) → `canonicalizePath` (realpath) | the git root walk and the realpath of the resolved paths | the `.git` marker (r3: contained); the realpath targets stay inside the output directory |
| A4 | `package-manager.js` `findGitRepoRoot:277`, `collectAncestorAgentsSkillDirs:290`, `addAutoDiscoveredResources:1979`, `resolve:730` (**not in the pinned bundle**; the source quoted by root) | ancestor walk to the filesystem root | the `.git` marker (r2 failed here, r3 passed) |
| A5 | `resource-loader.js:268` `settingsManager.reload()` → `settings-manager.js` (**not in the pinned bundle**); also `agent-session.js:2215-2219` `createAllToolDefinitions(this._cwd, {read, bash: {commandPrefix, shellPath}})` → `settingsManager.getShellCommandPrefix()` / `getShellPath()` (**not auditable from the supplied bytes**) | not auditable from the supplied bytes | constructed with `(cwd, agentDir)` of the synthetic tree; r3 passed the `reload()` point. The `_buildRuntime` getters were **not** reached in r3; if one of them reads outside the synthetic tree, the failure surfaces with the captured `code`/`permission`/`resource` fields, and it would be answered with a Pi option or a synthetic fixture, never with a widened permission |
| A6 | `resource-loader.js:270-271` `packageManager.resolve()` and `resolveExtensionSources()` | not auditable (`package-manager.js` not supplied) | r3 passed this point |
| A7 | `resource-loader.js:334/347/360` `updateSkillsFromPaths` / `updatePromptsFromPaths` / `updateThemesFromPaths` → `skills.js`, `prompt-templates.js`, `modes/interactive/theme/theme.js` (**not supplied**) | the paths come from the package manager's resolved paths (the synthetic tree) | r3 passed these; the r3 fatal was later, at `:374` |
| A8 | `resource-loader.js:809-832` `discoverSystemPromptFile` / `discoverAppendSystemPromptFile` | `join(cwd, CONFIG_DIR_NAME, "SYSTEM.md")` and `join(agentDir, "SYSTEM.md")` | the synthetic tree; no ancestor walk |
| A9 | `resource-loader.js:22-32` `resolvePromptInput` | `existsSync` / `readFileSync` of the discovered path | the synthetic tree (A8) |
| A10 | `sdk.js:67` `process.cwd()` | only when `options.cwd` is absent | the oracle always passes `cwd` |
| A11 | `sdk.js` `createAgentSession` → `ModelRuntime.create({authPath, modelsPath})`, `SettingsManager.create(cwd, agentDir)`, `SessionManager.inMemory()`; `sdk.js` constructs its own `DefaultResourceLoader` only when none is given | the agent dir and the cwd; the SDK's own loader would carry the context-file walk | the synthetic tree; no credential exists there; the oracle always passes its own resource loader, so the SDK never constructs one |
| A12 | `agent-session.js:738-766` `_rebuildSystemPrompt` | reads the loader's skills, context files and prompt (already resolved) | A1 leaves the context files empty; the prompt's tool block and guidelines are unaffected |
| A13 | `agent-session.js:2196` `getExtensions()`, `:2211-2239` `_buildRuntime` | the extensions the oracle injected with the real loader | the real loader |
| A14 | `config.js` `getAgentDir()` → `os.homedir()` (**not in the pinned bundle**) | the home directory | `PI_CODING_AGENT_DIR` points at the synthetic agent dir before the import |
| A15 | `os.tmpdir()` | no match in the supplied pinned files | - |

### The `.git` marker is a fixture, not a repository
The pinned package manager walks up from a directory until it finds a `.git`
entry and the ancestor collection stops at that root:

```js
let dir = resolve(startDir);
while (true) {
    if (existsSync(join(dir, ".git"))) return dir;
    const parent = dirname(dir);
    if (parent === dir) return null;
    dir = parent;
}
```

Above the output directory the permission model denies the read, so that walk
fails. The oracle therefore materialises an **empty `.git` directory** as a
marker in the case working directory and in the synthetic agent and home
directories, so the real walk terminates inside the synthetic tree. The
permission set is not widened for it.

The marker is a marker only: it holds no repository data, no git command is
run, no repository metadata is read, no repository behaviour is claimed or
observed, and no git process, trust or approval setting is touched. The marker
paths are recorded per case (`fixture_git_markers`) and the subject is listed in
the exclusions.

## The scenario matrix

`scenarios.mjs` is the matrix; the row count is what the matrix yields. It is
not padded to the `host-tools` 90-row target of the ext-host brief: the
registry surface reachable through real methods is smaller than that, and the
difference is reported here rather than filled with invented rows.

**28 scenarios: 8 in the loader layer, 20 in the session layer.**

Layer A (loader and runner):

* `loader-extensions-in-load-order`
* `loader-within-extension-same-name`
* `loader-across-extension-same-name`
* `loader-prebind-actions-throw`
* `loader-postbind-actions-reach-the-session-service`
* `loader-factory-failure-discards-the-extension`
* `loader-conflict-diagnostics-between-extensions`
* `loader-prototype-like-tool-names`

Layer B (AgentSession registry, selection, prompt):

* `session-default-startup-active-set`
* `session-direct-set-unknown-name-only`
* `session-direct-set-order-preserved`
* `session-direct-set-duplicates-preserved`
* `session-direct-set-empty-list`
* `session-direct-set-mixed-known-and-unknown`
* `session-direct-set-then-refresh-deduplicates`
* `session-late-register-adds-a-tool`
* `session-late-register-same-name-replaces-the-definition`
* `session-allowed-tools-list`
* `session-allowed-tools-empty`
* `session-no-tools-all`
* `session-excluded-builtin-tool`
* `session-excluded-extension-tool`
* `session-sdk-custom-tool`
* `session-sdk-custom-tool-shadows-a-builtin`
* `session-extension-shadows-a-builtin`
* `session-prompt-block-after-a-direct-set`
* `session-reload-keeps-the-active-set`
* `session-prototype-like-tool-names`

The matrix deliberately pairs the two different de-duplication points of Pi: the
direct `setActiveToolsByName` keeps a repeated name, and only the registry
refresh collapses repeats. It also keeps the two different same-name rules:
across extensions the runner keeps the **first** registration, while the
session's registry map replaces the entry of a same-named builtin.

## Scenario expectations

Each scenario declares what must be true of the run for its observation to be
valid:

| Declaration | Meaning |
| --- | --- |
| `loader_errors` | the number of extension load errors the scenario declares (the factory failure scenario declares 1; every other scenario declares 0) |
| `prebind_throws` | the extensions whose pre-bind action probe must have thrown for every probed action |
| `step_failures` | the steps that are allowed to fail (none in the current matrix) |

The declarations are authored in `scenarios.mjs`. They are **never derived from
a case id at run time**, and an observation is never adjusted to fit one. A
declaration that does not hold, a step failure that was not declared, an
operational error of the layer (for example a conflict detection that could
not run) or a prompt section that could not be extracted makes the **run
invalid**: the raw error is kept in the case record and the run exits 2. The
expected factory load failure and the expected pre-bind errors are declared
outcomes, not accidents.

## Exclusions

`EXCLUSIONS` in `scenarios.mjs` records, with the reason, what the oracle does
not drive: the model switch (no credentials, no model), the `session_start`
event delivery, compaction and provider request bodies, any published-tool
count limit, the factory re-run inside a real reload (the oracle injects the
extension set instead of walking an installed package), and git repository
semantics (the `.git` marker is a fixture, not a repository).

## Limits

* The reference is **not** in this directory and was **not** produced here: this
  lane does not run Node, so no file under `tools/ext_registry_oracle/` contains
  an observed Pi value.
* The scenario set is finite evidence about the registry, not an exhaustive
  characterisation of Pi.
* Layer A observes the loader and the runner with an observational session
  service; the registry rules it shows are the loader's and the runner's, not
  the session's.
* The oracle needs the installed Pi package to have its own dependencies
  resolvable (`jiti`, the agent core, pi-ai). A missing dependency or a denied
  read surfaces as a raw error in the case record and an invalid run, never as
  a silent pass.

## Files

```text
tools/ext_registry_oracle/README.md
tools/ext_registry_oracle/pins.json
tools/ext_registry_oracle/run.mjs
tools/ext_registry_oracle/scenarios.mjs
tools/ext_registry_oracle/lib/expectations.mjs
tools/ext_registry_oracle/lib/errors.mjs
tools/ext_registry_oracle/lib/profile.mjs
tools/ext_registry_oracle/lib/pi.mjs
tools/ext_registry_oracle/lib/loader-layer.mjs
tools/ext_registry_oracle/lib/session-layer.mjs
tools/ext_registry_oracle/fixtures/ext-a.js
tools/ext_registry_oracle/fixtures/ext-b.js
tools/ext_registry_oracle/fixtures/ext-c.js
tools/ext_registry_oracle/fixtures/ext-d.js
tools/ext_registry_oracle/fixtures/ext-fail.js
```
