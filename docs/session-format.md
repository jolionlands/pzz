# Session format

pz stores sessions in Pi v3 JSONL: a session header followed by entries linked
by `id` and `parentId`. Each line is a UTF-8 JSON object ending in a newline.

```jsonl
{"type":"session","version":3,"id":"example","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/work"}
{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"hello","timestamp":1}}
{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"hi"}],"timestamp":2,"stopReason":"stop"}}
```

The format is Pi 1.4.0's (`pi-coding-agent/docs/session-format.md` and
`core/session-manager.js`), so a session written by pi opens in pz and the
other way round. The rest of this document describes the entries, the way the
model context is built from them, and the pz-specific parts of the lifecycle.

The raw document is authoritative. Appending, forking and compacting preserve
unknown fields, custom entries, labels, abandoned branches, images and provider
metadata. Replayed events are derived views of the selected branch. Invalid
graphs, duplicate IDs, future versions and incomplete final lines fail before
publication.

Automatic saves wait for a user or assistant message, including an empty
stopped reply. A Pi-mode ! command creates one bashExecution message.
Before the first prompt the shell result remains available in memory for
the next turn. The !! shortcut stays local and adds no session entry.
Reopening a saved bashExecution shows its own output and exit or cancellation
status. Excluded entries appear dimmed locally. Model requests, summaries,
Blackhole observation and recall omit them. This does not redact older
summaries or observations that already contain the text.

Streaming deltas group into ordinary Pi assistant messages. Namespaced
`pz.events` custom entries retain the exact internal event batches. New text is
sanitized for UTF-8 before persistence. Existing parsed raw values are retained.

## File Location

```
~/.pi/agent/sessions/--<path>--/<timestamp>_<session-id>.jsonl
```

`<path>` is the working directory the run started in: the leading path
separator is removed and every `/`, `\` and `:` becomes `-`, so
`/home/user/project` becomes `--home-user-project--` and `C:\Users\alice`
becomes `--C--Users-alice--`. `<timestamp>` is the ISO creation time with `:`
and `.` replaced by `-`, and `<session-id>` is the session id (a UUID unless
`--session-id` names one).

That is a Pi-profile run. Plain `pz` starts in one when Pi's agent directory
exists (`PI_CODING_AGENT_DIR`, or `<home>/.pi/agent`; `--native` opts out), and
`--pi-profile <path>` selects a directory by name. A native pz run keeps its own
directory
(`session_dir` in the configuration, `.pz/sessions` by default) and its own
name, `<session-id>.jsonl`. Every reader accepts both names, so a session is
opened by the id in the name either way; `--session <path|partial-id>` reads a
path as a path, an exact id as that session and anything else as a prefix of an
id, and `--fork <path|id>` copies the resolved session into a new session named
by the same rules.

## Session Version

The header carries the version of the file:

- **Version 1**: a linear entry sequence (legacy; migrated on load)
- **Version 2**: a tree of `id`/`parentId` links
- **Version 3**: the `hookMessage` role renamed to `custom`

pz writes version 3 (`pi_format.current_version`) and reads 1, 2 and 3. A v1
file is migrated on load: every entry gets an id, the entries are chained by
`parentId`, and a compaction's `firstKeptEntryIndex` becomes
`firstKeptEntryId`. A v2 file only needs the `hookMessage` rename.

## Entry Base

Every entry except the header has:

```typescript
interface SessionEntryBase {
  type: string;
  id: string;                 // usually an 8-character hex id
  parentId: string | null;    // the parent entry; null for a root entry
  timestamp: string;          // ISO 8601
}
```

Entry timestamps are ISO 8601 strings. The timestamp *inside* a message is a
Unix timestamp in milliseconds.

## Entry Types

### SessionHeader

The first line of the file. Metadata only: it is not part of the tree.

```json
{"type":"session","version":3,"id":"uuid","timestamp":"2024-12-03T14:00:00.000Z","cwd":"/path/to/project"}
```

A session created from another one (a fork, or `newSession({ parentSession })`)
names its source:

```json
{"type":"session","version":3,"id":"uuid","timestamp":"2024-12-03T14:00:00.000Z","cwd":"/path/to/project","parentSession":"/path/to/original/session.jsonl"}
```

### SessionMessageEntry

A message of the conversation. The `message` field holds the message object.

A **system** message carries the prompt and the tool loadout: the first
request of a session persists one with every prompt section and tool
declaration, and a later change persists as a system message that patches
`sections` by name (`null` removes one) and lists `toolsAdded` and
`toolsRemoved`. Replaying the system messages in order yields the current
prompt and tools; there is no separate prompt state entry.

```json
{"type":"message","id":"a0b1c2d3","parentId":null,"timestamp":"2024-12-03T14:00:00.000Z","message":{"role":"system","content":"","sections":{"preamble":"You are an expert coding assistant...","tools":"<tools>\n- read: ...\n</tools>","cwd":"/project"},"toolsAdded":[{"name":"read","description":"...","parameters":{}}],"timestamp":1733234400000}}
{"type":"message","id":"d4e5f6g7","parentId":"c3d4e5f6","timestamp":"2024-12-03T14:04:00.000Z","message":{"role":"system","content":"","sections":{"skills":"<skills>...</skills>"},"toolsRemoved":[{"name":"write"}],"timestamp":1733234640000}}
```

A system message with a null `content` is replayed as the empty string
(`session-manager.js`: a session file is parsed without validation, so an old
or hand-edited file may hold one).

Sessions created before system messages existed have no leading system
message; the first request then declares the current prompt as a later system
message, which replays the same way.

```json
{"type":"message","id":"a1b2c3d4","parentId":"prev1234","timestamp":"2024-12-03T14:00:01.000Z","message":{"role":"user","content":"Hello","timestamp":1733234401000}}
{"type":"message","id":"b2c3d4e5","parentId":"a1b2c3d4","timestamp":"2024-12-03T14:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Hi!"}],"api":"anthropic-messages","provider":"anthropic","model":"claude-sonnet-4-5","usage":{},"stopReason":"stop","timestamp":1733234402000}}
{"type":"message","id":"c3d4e5f6","parentId":"b2c3d4e5","timestamp":"2024-12-03T14:00:03.000Z","message":{"role":"toolResult","toolCallId":"call_123","toolName":"bash","content":[{"type":"text","text":"output"}],"isError":false,"timestamp":1733234403000}}
```

An assistant message names the model that produced it.

### ModelChangeEntry

Written when the model changes mid-session. The latest entry is the selected
model.

```json
{"type":"model_change","id":"d4e5f6g7","parentId":"c3d4e5f6","timestamp":"2024-12-03T14:05:00.000Z","provider":"openai","modelId":"gpt-4o"}
```

### ThinkingLevelChangeEntry

Written when the thinking (reasoning) level changes.

```json
{"type":"thinking_level_change","id":"e5f6g7h8","parentId":"d4e5f6g7","timestamp":"2024-12-03T14:06:00.000Z","thinkingLevel":"high"}
```

### UsageEntry

Records model-attributed usage that is not an assistant message and does not
participate in the model context. `kind` is an arbitrary string naming the
operation; cache warming, for example, uses `"cache_warm"`.

```json
{"type":"usage","id":"f6g7h8i9","parentId":"e5f6g7h8","timestamp":"2024-12-03T14:08:00.000Z","kind":"cache_warm","provider":"anthropic","model":"claude-sonnet-4-5","usage":{"input":0,"output":0,"cacheRead":50000,"cacheWrite":0,"totalTokens":50000}}
```

A usage entry counts towards the session's token and cost totals. It is
hidden from the conversation tree, and an unknown `kind` is an ordinary usage
entry rather than an error.

### CompactionEntry

Written when the context is compacted. It stores a summary of the earlier
messages and the complete system prompt and tool checkpoint.

```json
{"type":"compaction","id":"f6g7h8i9","parentId":"e5f6g7h8","timestamp":"2024-12-03T14:10:00.000Z","summary":"User discussed X, Y, Z...","firstKeptEntryId":"c3d4e5f6","tokensBefore":50000,"systemMessage":{"role":"system","content":"You are a coding assistant.","sections":{},"toolsAdded":[],"timestamp":1733235000000}}
```

`firstKeptEntryId` is required. It names the first entry that is kept from
before the compaction entry. Rebuilding the context replaces the older
summarized entries with the compaction summary and keeps the range that
begins at this entry. A compaction that keeps nothing stores its own id in
`firstKeptEntryId`, so no preceding entry is retained.

Optional fields:

- `systemMessage`: the replayed prompt sections and tool declarations at the
  compaction boundary. It becomes the leading system message of the compacted
  context, and the system messages among the kept entries are dropped in its
  favor. It is absent on older session entries.
- `usage`: the model usage of the summary request; it counts towards the
  session's token and cost totals.
- `details`: implementation-specific data (the files read and modified, for
  the default compaction).
- `fromHook`: `true` when an extension wrote the entry.

The legacy `retainedTail` field is gone: 1.4.0 removed it from the format.
An entry that still carries one is read as an ordinary compaction, and the
field is ignored (it is kept verbatim in a read/rewrite cycle, because pz
never prunes a field it does not model).

### ContextEditEntry

An append-only edit of one earlier context-producing entry. It changes only
the future model context; the target entry and its metadata stay as they are
in the raw history, the user interface, the exports and the session
accounting.

```json
{"type":"context_edit","id":"g6h7i8j9","parentId":"f6g7h8i9","timestamp":"2024-12-03T14:11:00.000Z","targetId":"c3d4e5f6","replacement":null}
```

The target may be a user, assistant, tool-result or custom-message entry. A
null `replacement` omits the target from the model context. A replacement
changes only the content of the target message; a string replacement of an
assistant or tool-result entry is normalized to one text block, because
those roles need a content array. When several edits target the same entry,
the latest edit on the active branch wins. The edits are branch-relative:
navigating to a point before the edit brings the target's original
contribution back.

### BranchSummaryEntry

Written when a branch is left behind with a summary of the abandoned path.

```json
{"type":"branch_summary","id":"g7h8i9j0","parentId":"a1b2c3d4","timestamp":"2024-12-03T14:15:00.000Z","fromId":"f6g7h8i9","summary":"Branch explored approach A..."}
```

`parentId` is the entry the new branch continues from, `fromId` the previous
leaf whose path was summarized.

### CustomEntry

Extension state. It does not participate in the model context.

```json
{"type":"custom","id":"h8i9j0k1","parentId":"g7h8i9j0","timestamp":"2024-12-03T14:20:00.000Z","customType":"my-extension","data":{"count":42}}
```

`customType` identifies the extension's entries on reload. pz writes one
entry of its own, `pz.events`, which holds the exact event records of the
run (`{version, entryIds, events, openAssistantId}`) so that a session can be
replayed with the same event boundaries it was written with.

### CustomMessageEntry

An extension-injected message that does participate in the model context.

```json
{"type":"custom_message","id":"i9j0k1l2","parentId":"h8i9j0k1","timestamp":"2024-12-03T14:25:00.000Z","customType":"my-extension","content":"Injected context...","display":true}
```

`content` is a string or an array of content blocks, and `display` decides
whether the transcript shows it.

### LabelEntry

A user-defined marker on an entry.

```json
{"type":"label","id":"j0k1l2m3","parentId":"i9j0k1l2","timestamp":"2024-12-03T14:30:00.000Z","targetId":"a1b2c3d4","label":"checkpoint-1"}
```

### SessionInfoEntry

Session metadata, for example the display name (`/name`, `--name`).

```json
{"type":"session_info","id":"k1l2m3n4","parentId":"j0k1l2m3","timestamp":"2024-12-03T14:35:00.000Z","name":"Refactor auth module"}
```

## Tree Structure

The entries normally form one tree, but the navigation can create more than
one root:

- a root entry has `parentId: null`; the first entry is the root
- every other entry names its parent
- branching adds children to an earlier entry
- the *leaf* is the current position in the tree

```
[user msg] ─── [assistant] ─── [user msg] ─── [assistant] ─┬─ [user msg] ← current leaf
                                                            │
                                                            └─ [branch_summary] ─── [user msg] ← alternate branch
```

## Context Building

`buildContextEntries()` walks from the current leaf to the root and produces
the active entry list, honouring the compaction:

1. collect the entries on the path
2. if the path holds one or more `compaction` entries, use the latest one:
   - the compaction entry comes first
   - the non-system entries from `firstKeptEntryId` up to the compaction entry
     come next
   - the entries after the compaction entry come last
3. the entries of the selected range are preserved as they are, so the
   transcript can still render them

`buildSessionProjection()` then applies the latest `context_edit` of each
selected target. It returns the model-visible messages together with their
source entries. An omitted target produces no message; a replacement keeps
the role and the metadata of the source entry and changes only the content.
The raw selected entries are not modified.

`buildSessionContext()` builds on that projection to produce the message list
for the model:

1. the current model and thinking level come from the whole path
2. the selected entries become messages:
   - `message` -> the stored message
   - `compaction` -> the complete system checkpoint, then the compaction
     summary
   - `branch_summary` -> the branch summary
   - `custom_message` -> the custom message
   - `context_edit` -> no message of its own
   - `usage` and `custom` -> no message

The compaction summary replaces the entries before `firstKeptEntryId`. The
system messages before the compaction are folded into the complete checkpoint
instead of being replayed from the retained range. The retained non-system
entries and every entry after the compaction stay available to the model.

In pz the same three steps are `pi_format.buildContextEntries()`,
`pi_format.applyContextEdits()` and `pi_interop.importEvents()`.

## Branches and Undo

The last physical entry selects the active branch. `/undo [n]` appends a custom
`pz.cursor` whose `parentId` points to the retained parent. A null parent selects
an empty branch. Earlier entries remain available to `/tree` and Pi readers.
Undo restores the selected prompt to the editor and does not revert filesystem
edits. Finish or cancel a busy turn before navigation.

The interactive `/tree` shows entries in the current document. Selecting a user
message opens it for editing at its parent. Other entries retain their context.
RPC exposes `tree`, `undo` with an optional positive `count`, and `navigate_tree`
with `targetId` (an entry ID, or `@root`). RPC Undo returns `prompt` and `steps`.

## Fork and compaction

A fork clones the complete document under a new header ID. `parentSession` is
the source's absolute filename. Existing destinations are refused.

Summary compaction appends a standard Pi `compaction` entry whose
`firstKeptEntryId` references the original retained user turn. Raw history stays
intact. Its checkpoint lives under `details.pz.checkpoint` in the same atomic
publication. No `.compact.json` sidecar is required. A request that would cut a
whole retained turn across an earlier compaction waits for a later turn boundary.
Validation without a summary does not reduce model context.

## Publication

PZ validates the full graph before saving. A writer holds the session sentinel
lock and checks the complete source fingerprint. A changed revision stops the
save. The resulting session must fit in 256 MiB. Fork and conversion require
an exclusive destination.

For a Pi v3 file of at least 256 KiB, a writer can append up to 1 MiB of
new rows in place. An unfinished assistant response can also change a row
several lines back. PZ can rewrite just the suffix starting at that row.
It preserves the intervening rows byte for byte and adds the new rows at
the end. The original and proposed suffixes must each fit in 1 MiB. PZ
uses this edit only when writing the undo record and the new suffix costs
fewer bytes than writing the entire new file.

The writer holds an exclusive file lock. It writes and syncs an undo record
in a private temporary file, then atomically renames it over the empty
sentinel. An append record (`pzundo1`) contains the new bytes. An edit
record (`pzundo2`) also contains the original suffix. For an edit, PZ
truncates the session at the start of the changed row and writes the new
suffix. It syncs the session before removing the sentinel. Removal commits
the save.

Readers hold a shared lock while reading. The picker, index and app
previews try the lock without waiting. They can skip a busy file. Imports,
exports, statistics and Blackhole scans refuse provisional data. These
readers leave any undo record for the session document reader.

After a process interruption, the document reader checks the file identity,
size, previous fingerprint, undo record and remaining bytes. A partial
suffix must match the beginning of the old or proposed suffix. Until the
commit point, recovery restores the previous revision even when the new
last line looks complete. If recovery itself stops during a write, it can
repeat from the same boundary. A mismatch stops recovery. Keep both files
for inspection. An empty sentinel can still require manual cleanup after
an interrupted writer. Verify the writer has exited first. Power failure
can also affect the durability of directory changes.

For larger edits, small files or a conflicting reader, PZ can stream
unchanged ranges into a synced temporary file and rename it atomically.
Migrations and parent-header edits use the editable document. External Pi
processes do not participate in PZ's locks. Close other writers before
editing the same session with both programs.

## Retired pz-v1 files

Normal resume refuses the old `{"version":1,"at_ms":...,"data":...}` stream.
Convert it explicitly into a new destination:

```powershell
pz session import --from pz-v1 old.jsonl converted.jsonl
```

Conversion validates the complete source and never replaces it or an existing
destination. Malformed or torn input publishes nothing. A prompt-only source has
no assistant message and is withheld. See [Sessions](sessions.md) for commands
and storage directory settings.

## Parsing Example

```typescript
import { readFileSync } from "fs";

const lines = readFileSync("session.jsonl", "utf8").trim().split("\n");

for (const line of lines) {
  const entry = JSON.parse(line);

  switch (entry.type) {
    case "session":
      console.log(`Session v${entry.version ?? 1}: ${entry.id}`);
      break;
    case "message":
      console.log(`[${entry.id}] ${entry.message.role}: ${JSON.stringify(entry.message.content)}`);
      break;
    case "compaction":
      console.log(`[${entry.id}] Compaction: ${entry.tokensBefore} tokens summarized`);
      break;
    case "branch_summary":
      console.log(`[${entry.id}] Branch from ${entry.fromId}`);
      break;
    case "usage":
      console.log(`[${entry.id}] Usage (${entry.kind}): ${entry.usage.totalTokens} tokens`);
      break;
    case "context_edit":
      console.log(`[${entry.id}] Context edit of ${entry.targetId}`);
      break;
    case "custom":
      console.log(`[${entry.id}] Custom (${entry.customType}): ${JSON.stringify(entry.data)}`);
      break;
    case "custom_message":
      console.log(`[${entry.id}] Extension message (${entry.customType}): ${entry.content}`);
      break;
    case "label":
      console.log(`[${entry.id}] Label "${entry.label}" on ${entry.targetId}`);
      break;
    case "model_change":
      console.log(`[${entry.id}] Model: ${entry.provider}/${entry.modelId}`);
      break;
    case "thinking_level_change":
      console.log(`[${entry.id}] Thinking: ${entry.thinkingLevel}`);
      break;
  }
}
```
