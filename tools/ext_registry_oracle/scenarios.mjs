// The scenario matrix of the extension registry oracle.
//
// Every scenario drives real Pi methods; nothing here states an observed
// value. The row count is what this matrix yields - it is not padded to any
// target, and a scenario that cannot be driven by a real method is recorded as
// an exclusion instead (see EXCLUSIONS below).
//
// `expect` holds the declarations of a scenario: what must be true of the run
// for the observation to be valid. A declaration that does not hold
// invalidates the run. The declarations are authored here, they are never
// derived from a case id at run time, and an observation is never adjusted to
// fit one.

const A = "ext-a.js";
const B = "ext-b.js";
const C = "ext-c.js";
const D = "ext-d.js";
const FAIL = "ext-fail.js";

/// The extensions that probe the action methods before bindCore. ext-a is the
/// one that probes them.
const PROBES = ["ext-a"];

export const EXCLUSIONS = [
    {
        subject: "model switch effect on the registry",
        reason:
            "setModel needs a configured provider and a real model. The oracle runs without credentials and without network, so the model switch is not driven. The source path that would be exercised is agent-session.js `_refreshCurrentModelFromRegistry`, which does not touch the tool registry.",
    },
    {
        subject: "session_start event delivery",
        reason:
            "bindExtensions() emits session_start to the extensions and installs the UI context. The registry is built by the constructor's _buildRuntime and does not depend on that event, so the oracle does not emit it.",
    },
    {
        subject: "compaction, summarisation and provider request bodies",
        reason:
            "Those need a model, a provider and credentials. They are outside the registry contract this oracle covers.",
    },
    {
        subject: "the published tool count limit",
        reason:
            "The oracle records what Pi publishes; it does not model or assert any capacity limit of the native port.",
    },
    {
        subject: "the reload path re-running the extension factories",
        reason:
            "The oracle supplies the extension set through the resource loader's own extensionsOverride option, so a reload reuses the extension objects the oracle loaded instead of walking an installed package and re-running the factories. The registry contents after a reload are observed; the factory re-run during a real reload is not.",
    },
    {
        subject: "git repository semantics",
        reason:
            "The pinned package manager walks up from a directory until it finds a .git entry and the ancestor collection stops there. Above the output directory the permission model denies the read, so an empty .git directory is materialised as a marker in the case working directory and in the synthetic agent and home directories. The marker holds no repository data, no git command is run, no repository metadata is read and no repository behaviour is claimed or observed.",
    },
    {
        subject: "the project context files",
        reason:
            "The pinned loadProjectContextFiles walks from the working directory to the filesystem root and checks the context file names in every ancestor, which leaves the sandbox. The oracle passes Pi's own noContextFiles option to the real DefaultResourceLoader, so the prompt is captured with no project context files. The context files are outside the X1 scope (registry, active tools, the tool-dependent prompt part) and are covered separately; the permission set is not widened and a denied read is never suppressed.",
    },
];

export const SCENARIOS = [
    // ---- Layer A: the real loader and the real ExtensionRunner -------------
    {
        id: "loader-extensions-in-load-order",
        group: "loader",
        layer: "loader",
        fixtures: [A, B],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "The registration order of two extensions and the runner's view of them.",
    },
    {
        id: "loader-within-extension-same-name",
        group: "loader",
        layer: "loader",
        fixtures: [A],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "One extension registers the same tool name twice.",
    },
    {
        id: "loader-across-extension-same-name",
        group: "loader",
        layer: "loader",
        fixtures: [A, B],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "Two extensions register the same tool name.",
    },
    {
        id: "loader-prebind-actions-throw",
        group: "loader",
        layer: "loader",
        fixtures: [A],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "The extension API's action methods before bindCore.",
    },
    {
        id: "loader-postbind-actions-reach-the-session-service",
        group: "loader",
        layer: "loader",
        fixtures: [A, B],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "The same action methods after bindCore, and the calls the session service received.",
    },
    {
        id: "loader-factory-failure-discards-the-extension",
        group: "loader",
        layer: "loader",
        fixtures: [FAIL],
        expect: {loader_errors: 1, prebind_throws: [], step_failures: []},
        note: "A factory that throws. The load error is the declared outcome of this scenario.",
    },
    {
        id: "loader-conflict-diagnostics-between-extensions",
        group: "loader",
        layer: "loader",
        fixtures: [A, B],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "The resource loader's own conflict detection over the loaded extensions.",
    },
    {
        id: "loader-prototype-like-tool-names",
        group: "loader",
        layer: "loader",
        fixtures: [D],
        expect: {loader_errors: 0, prebind_throws: [], step_failures: []},
        note: "Tool names that are also JavaScript prototype members.",
    },

    // ---- Layer B: the real AgentSession registry, selection and prompt -----
    {
        id: "session-default-startup-active-set",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A default session: the builtins and the extension tools after the constructor's registry refresh.",
    },
    {
        id: "session-direct-set-unknown-name-only",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [{op: "set_active_tools", args: {names: ["not_a_tool"]}}],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "setActiveToolsByName with a name the registry does not hold.",
    },
    {
        id: "session-direct-set-order-preserved",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [{op: "set_active_tools", args: {names: ["write", "read"]}}],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "setActiveToolsByName with names in a different order than the registry.",
    },
    {
        id: "session-direct-set-duplicates-preserved",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [{op: "set_active_tools", args: {names: ["read", "read", "bash"]}}],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "setActiveToolsByName with a repeated name.",
    },
    {
        id: "session-direct-set-empty-list",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [{op: "set_active_tools", args: {names: []}}],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "setActiveToolsByName with an empty list.",
    },
    {
        id: "session-direct-set-mixed-known-and-unknown",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [{op: "set_active_tools", args: {names: ["probe_a", "not_a_tool", "probe_b"]}}],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "setActiveToolsByName with known and unknown names mixed.",
    },
    {
        id: "session-direct-set-then-refresh-deduplicates",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [
            {op: "set_active_tools", args: {names: ["read", "read", "bash"]}},
            {op: "refresh_registry", args: {options: {}}},
        ],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A duplicated active set followed by a registry refresh.",
    },
    {
        id: "session-late-register-adds-a-tool",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [
            {
                op: "late_register",
                args: {
                    extension: "ext-b",
                    name: "probe_b_late",
                    description: "Probe B tool, registered after bind",
                    parameters: {type: "object", properties: {}},
                    promptSnippet: "Probe B late snippet",
                },
            },
        ],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A tool registered after the session was built.",
    },
    {
        id: "session-late-register-same-name-replaces-the-definition",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [
            {
                op: "late_register",
                args: {
                    extension: "ext-b",
                    name: "probe_b",
                    description: "Probe B tool, registered again after bind",
                    parameters: {type: "object", properties: {}},
                },
            },
        ],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A tool registered after bind under a name the registry already holds.",
    },
    {
        id: "session-allowed-tools-list",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {tools: ["read", "probe_a"]},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A session created with an allowed tool list.",
    },
    {
        id: "session-allowed-tools-empty",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {tools: []},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A session created with an empty allowed tool list.",
    },
    {
        id: "session-no-tools-all",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {noTools: "all"},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A session created with noTools set to all.",
    },
    {
        id: "session-excluded-builtin-tool",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {excludeTools: ["bash"]},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A session created with an excluded builtin tool.",
    },
    {
        id: "session-excluded-extension-tool",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {excludeTools: ["probe_a"]},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A session created with an excluded extension tool.",
    },
    {
        id: "session-sdk-custom-tool",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {
            customTools: [
                {
                    name: "probe_sdk",
                    description: "SDK probe tool",
                    parameters: {type: "object", properties: {}},
                    promptSnippet: "SDK probe snippet",
                    promptGuidelines: ["SDK probe guideline"],
                },
            ],
        },
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A session created with a custom SDK tool.",
    },
    {
        id: "session-sdk-custom-tool-shadows-a-builtin",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {
            customTools: [
                {
                    name: "read",
                    description: "SDK read tool",
                    parameters: {type: "object", properties: {path: {type: "string"}}},
                    promptSnippet: "SDK read snippet",
                },
            ],
        },
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "An SDK tool registered under a builtin name.",
    },
    {
        id: "session-extension-shadows-a-builtin",
        group: "session",
        layer: "session",
        fixtures: [A, C],
        sessionOptions: {},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "An extension tool registered under a builtin name.",
    },
    {
        id: "session-prompt-block-after-a-direct-set",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [{op: "set_active_tools", args: {names: ["probe_a", "probe_a", "read"]}}],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "The prompt's tool block after a direct set with a repeated name.",
    },
    {
        id: "session-reload-keeps-the-active-set",
        group: "session",
        layer: "session",
        fixtures: [A, B],
        sessionOptions: {},
        steps: [
            {op: "set_active_tools", args: {names: ["read", "probe_a"]}},
            {op: "reload"},
        ],
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "A reload after a direct set. The extension objects are the oracle's own; see the exclusions.",
    },
    {
        id: "session-prototype-like-tool-names",
        group: "session",
        layer: "session",
        fixtures: [A, D],
        sessionOptions: {},
        expect: {loader_errors: 0, prebind_throws: PROBES, step_failures: []},
        note: "Tool names that are also JavaScript prototype members, in the registry and in the prompt.",
    },
];
