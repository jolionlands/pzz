# Provenance: the `pi-subagents` 0.73.1 subagents guide

Everything under this directory is the owner's `pi-subagents` 0.73.1 package's
own markdown, byte for byte, and nothing here is edited by pz. `/subagents-guide`
serves it (`src/app/subagents_cmds.zig`, `guideReport`), the way the package's
`readSubagentGuide` (`src/extension/subagent-guide.js:23-45`) serves the files of
its own installation.

The package is mirrored in this repository at
`.pi-ref/packages/pi-subagents@0.73.1/` (commit `7613250`). Each file below was
taken from that mirror with `git show 7613250:<path>`, so the bytes pz shows are
the bytes the package ships.

| pz file | package file (`file:line` of the guide that names it) | bytes |
|---|---|---|
| `README.md` | `README.md`; the `overview` topic (`subagent-guide.js:33-35`) | 8731 |
| `docs/workflows.md` | `docs/workflows.md` | 42793 |
| `docs/agents.md` | `docs/agents.md` | 50132 |
| `docs/missions.md` | `docs/missions.md` | 9466 |
| `docs/observability.md` | `docs/observability.md` | 26056 |
| `docs/tool-reference.md` | `docs/tool-reference.md` | 56326 |
| `docs/configuration.md` | `docs/configuration.md` | 48435 |
| `docs/models.md` | `docs/models.md` | 14322 |
| `docs/watchdog.md` | `docs/watchdog.md` | 15300 |
| `docs/extension-api.md` | `docs/extension-api.md` | 49359 |
| `council/SKILL.md` | `skills/council-mode/SKILL.md`; the `council` topic (`subagent-guide.js:18-22`) | 4311 |
| `council/pass-contracts.md` | `skills/council-mode/references/pass-contracts.md` | 4565 |
| `council/execution-controls.md` | `skills/pi-subagents/references/execution-controls.md` | 51536 |

The eleven topics are the package's `SUBAGENT_GUIDE_TOPICS`
(`subagent-guide.js:5-17`). A topic other than `overview` and `council` reads
`docs/<topic>.md`; `overview` reads `README.md`; `council` reads the three files
above, each behind a `<!-- <package path> -->` marker, in the package's order.
`docs/standalone-background.md` is in the package and is not a guide topic, so
it is not vendored.

These files are not a pz-authored description of the package: they are the
package's documentation of features pz does not carry (missions, the watchdog,
workflows, and so on). pz shows them verbatim because that is what the command
does in Pi.
