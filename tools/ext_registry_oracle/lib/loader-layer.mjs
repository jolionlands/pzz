// Layer A: the real Pi loader and the real ExtensionRunner.
//
// The extension factories run inside the real loader. bindCore is given
// observational stubs for the session service: they record what the session
// would have been asked and return benign values. No registry, selection or
// prompt rule is re-implemented here; every observation is read back from the
// real objects.
import {captureError} from "./errors.mjs";
export async function runLoaderCase({pi, profile, cwd, extensionPaths}) {
    const errors = [];
    const runtime = pi.loader.createExtensionRuntime();
    const bus = pi.eventBus.createEventBus();

    const loaded = await pi.loader.loadExtensions(extensionPaths, cwd, bus, runtime);

    // What each extension registered, in its own Map order.
    const registrations = loaded.extensions.map((ext) => ({
        path: ext.path,
        tools: [...ext.tools.entries()].map(([name, entry]) => ({
            name,
            description: entry.definition?.description ?? null,
            parameters: entry.definition?.parameters ?? null,
            promptSnippet: entry.definition?.promptSnippet ?? null,
            promptGuidelines: entry.definition?.promptGuidelines ?? null,
            sourceInfo: entry.sourceInfo ?? null,
        })),
    }));

    const calls = [];
    const runner = new pi.runner.ExtensionRunner(
        loaded.extensions,
        loaded.runtime,
        cwd,
        observationalSessionManager(),
        observationalModelRegistry(),
    );
    runner.bindCore(observationalActions(calls), observationalContextActions(cwd), observationalProviderActions());

    // The runner's own view of the registrations: first registration per name
    // wins across extensions.
    const allRegistered = runner.getAllRegisteredTools().map((tool) => ({
        name: tool.definition?.name ?? null,
        description: tool.definition?.description ?? null,
        sourceInfo: tool.sourceInfo ?? null,
    }));

    // After bindCore the captured extension API reaches the stubs.
    const probe = globalThis.__pz_ext_registry_probe ?? {};
    const postBind = {};
    for (const [key, entry] of Object.entries(probe)) {
        if (!entry?.pi) continue;
        postBind[key] = {};
        for (const [op, call] of [
            ["getActiveTools", () => entry.pi.getActiveTools()],
            ["getAllTools", () => entry.pi.getAllTools()],
            ["setActiveTools", () => entry.pi.setActiveTools(["read"])],
        ]) {
            try {
                const value = call();
                postBind[key][op] = {threw: false, value};
            } catch (error) {
                postBind[key][op] = {
                    threw: true,
                    name: error?.name ?? null,
                    message: error?.message ?? String(error),
                };
            }
        }
    }

    // The resource loader's own conflict detection, run on the loaded
    // extensions with a real loader instance.
    const conflictDiagnostics = [];
    try {
        const settings = pi.settingsManager.SettingsManager.create(cwd, profile.agentDir);
        const resourceLoader = new pi.resourceLoader.DefaultResourceLoader({
            cwd,
            agentDir: profile.agentDir,
            settingsManager: settings,
            // Pi's own option. The loader layer never calls reload(), so no
            // walk happens here; the option is set so that no code path of
            // this instance can start the unconditional context-file walk
            // (resource-loader.js:96-119) that leaves the sandbox.
            noContextFiles: true,
        });
        const conflicts = resourceLoader.detectExtensionConflicts(loaded.extensions);
        conflictDiagnostics.push(...conflicts);
    } catch (error) {
        errors.push({
            where: "detectExtensionConflicts",
            ...captureError(error),
        });
    }

    return {
        loader: {
            extension_paths: loaded.extensions.map((ext) => ext.path),
            load_errors: loaded.errors,
            registrations,
            all_registered_tools: allRegistered,
            conflict_diagnostics: conflictDiagnostics,
            prebind_probe: Object.fromEntries(
                Object.entries(probe).map(([key, entry]) => [key, entry?.prebind ?? null]),
            ),
            postbind_probe: postBind,
        },
        session_service_calls: calls,
        errors,
    };
}

/// Observational stubs for the session service the runner binds. They record
/// the call and return a benign value; they never emulate a registry rule.
function observationalActions(calls) {
    const record = (op) => (...args) => {
        calls.push({op, args});
    };
    return {
        sendMessage: record("sendMessage"),
        sendUserMessage: record("sendUserMessage"),
        appendEntry: record("appendEntry"),
        setSessionName: record("setSessionName"),
        getSessionName: () => "synthetic-session",
        setLabel: record("setLabel"),
        getActiveTools: () => {
            calls.push({op: "getActiveTools", args: []});
            return [];
        },
        getAllTools: () => {
            calls.push({op: "getAllTools", args: []});
            return [];
        },
        setActiveTools: (names) => {
            calls.push({op: "setActiveTools", args: [names]});
        },
        refreshTools: () => {
            calls.push({op: "refreshTools", args: []});
        },
        getCommands: () => {
            calls.push({op: "getCommands", args: []});
            return [];
        },
        setModel: () => {
            calls.push({op: "setModel", args: []});
            return false;
        },
        getThinkingLevel: () => "off",
        setThinkingLevel: record("setThinkingLevel"),
    };
}

function observationalContextActions(cwd) {
    return {
        getModel: () => undefined,
        getScopedModels: () => [],
        isIdle: () => true,
        isProjectTrusted: () => true,
        getSignal: () => undefined,
        abort: () => {},
        hasPendingMessages: () => false,
        shutdown: () => {},
        getContextUsage: () => undefined,
        compact: () => {},
        getSystemPrompt: () => "",
        getSystemPromptOptions: () => ({cwd}),
    };
}

function observationalProviderActions() {
    return {
        registerProvider: () => {},
        unregisterProvider: () => {},
    };
}

function observationalSessionManager() {
    return {
        getSessionFile: () => undefined,
        getSessionId: () => "synthetic-session",
        getCwd: () => undefined,
    };
}

function observationalModelRegistry() {
    return {
        registerProvider: () => {},
        unregisterProvider: () => {},
        getModel: () => undefined,
    };
}
