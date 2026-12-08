// Layer B: the real Pi AgentSession registry, selection and prompt.
//
// The extension factories run in the real loader, the real DefaultResourceLoader
// is constructed with that loader result, and the real createAgentSession
// builds a real AgentSession. Every registry, selection and prompt value is
// read back from the real session object. The only substitution is documented:
// the real loader result is handed to the real resource loader through its own
// `extensionsOverride` option, so the factories still run in the real loader.
import {captureError} from "./errors.mjs";
export async function runSessionCase({pi, profile, cwd, extensionPaths, sessionOptions, steps}) {
    const errors = [];
    const runtime = pi.loader.createExtensionRuntime();
    const bus = pi.eventBus.createEventBus();
    const loaded = await pi.loader.loadExtensions(extensionPaths, cwd, bus, runtime);

    const settings = pi.settingsManager.SettingsManager.create(cwd, profile.agentDir);
    const resourceLoader = new pi.resourceLoader.DefaultResourceLoader({
        cwd,
        agentDir: profile.agentDir,
        settingsManager: settings,
        // Pi's own option (resource-loader.js:174, used at :372-379):
        // `agentsFiles: this.noContextFiles ? [] : loadProjectContextFiles(...)`.
        //
        // The context-file walk (resource-loader.js:96-119) is unconditional:
        // it walks from the working directory to the filesystem root and checks
        // AGENTS.override.md/AGENTS.md/AGENTS.MD/CLAUDE.md/CLAUDE.MD in every
        // ancestor (:106-117), so it leaves the sandbox and the permission
        // model denies the read. `agentsFilesOverride` does not help: it is
        // applied after the walk (:379).
        //
        // Context files are outside the X1 scope (the registry, the active
        // tools and the tool-dependent part of the prompt) and are covered
        // separately. The permission set is not widened for them and a denied
        // read is never caught or suppressed.
        noContextFiles: true,
        // The real loader's option is a function over the loaded result. The
        // extensions the oracle loaded with the real loader replace whatever
        // the profile walk found, and both error lists are kept.
        extensionsOverride: (loadedResult) => ({
            extensions: loaded.extensions,
            errors: [...loadedResult.errors, ...loaded.errors],
            runtime: loaded.runtime,
        }),
    });
    await resourceLoader.reload();

    const created = await pi.sdk.createAgentSession({
        cwd,
        agentDir: profile.agentDir,
        sessionManager: pi.sessionManager.SessionManager.inMemory(),
        settingsManager: settings,
        // The oracle always passes its own resource loader, so the SDK never
        // constructs one of its own (sdk.js creates one only when none is
        // given, and that loader would carry the context-file walk).
        resourceLoader,
        ...sessionOptions,
    });
    const session = created.session;

    const stepResults = [];
    for (const step of steps ?? []) {
        const entry = {op: step.op, args: step.args ?? null};
        try {
            if (step.op === "set_active_tools") {
                // The real public method. It keeps registry-known names in the
                // given order and does not deduplicate.
                session.setActiveToolsByName(step.args.names);
                entry.result = {active_names: session.getActiveToolNames()};
            } else if (step.op === "refresh_registry") {
                // The real method the session binds to `refreshTools`.
                session._refreshToolRegistry(step.args.options);
                entry.result = {active_names: session.getActiveToolNames()};
            } else if (step.op === "late_register") {
                // A real post-bind registration through the captured extension
                // API: the real loader API writes the extension tool Map and
                // calls the session's own refresh.
                const probe = globalThis.__pz_ext_registry_probe ?? {};
                const target = probe[step.args.extension];
                if (!target?.pi) throw new Error(`no captured api for ${step.args.extension}`);
                target.pi.registerTool({
                    name: step.args.name,
                    description: step.args.description ?? "",
                    parameters: step.args.parameters ?? {type: "object", properties: {}},
                    promptSnippet: step.args.promptSnippet,
                    promptGuidelines: step.args.promptGuidelines,
                });
                entry.result = {active_names: session.getActiveToolNames()};
            } else if (step.op === "reload") {
                await session.reload();
                entry.result = {active_names: session.getActiveToolNames()};
            } else {
                throw new Error(`unknown step op: ${step.op}`);
            }
            entry.ok = true;
        } catch (error) {
            entry.ok = false;
            entry.error = captureError(error);
        }
        stepResults.push(entry);
    }

    const promptSections = extractPromptSections(session.systemPrompt ?? null);

    const observed = {
        extension_source: "loadExtensions+extensionsOverride",
        // The prompt was captured with Pi's own noContextFiles option, so the
        // project context files are not part of this observation.
        context_files_option: "noContextFiles: true",
        agents_files: session._resourceLoader?.getAgentsFiles?.()?.agentsFiles ?? null,
        loaded_extension_paths: loaded.extensions.map((ext) => ext.path),
        loader_errors: loaded.errors,
        prebind_probe: Object.fromEntries(
            Object.entries(globalThis.__pz_ext_registry_probe ?? {}).map(([key, entry]) => [key, entry?.prebind ?? null]),
        ),
        resource_loader_extension_paths:
            session._resourceLoader?.getExtensions?.()?.extensions?.map((ext) => ext.path) ?? [],
        active_names: session.getActiveToolNames(),
        agent_state_tool_names: session.agent?.state?.tools?.map((tool) => tool.name) ?? null,
        all_tools: session.getAllTools(),
        tool_registry_names: session._toolRegistry ? [...session._toolRegistry.keys()] : null,
        tool_definition_names: session._toolDefinitions ? [...session._toolDefinitions.keys()] : null,
        prompt_snippets: session._toolPromptSnippets ? Object.fromEntries([...session._toolPromptSnippets.entries()]) : null,
        prompt_guidelines: session._toolPromptGuidelines ? Object.fromEntries([...session._toolPromptGuidelines.entries()]) : null,
        prompt_tool_block: promptSections.tool_block,
        prompt_guidelines_block: promptSections.guidelines_block,
        prompt_sections_errors: promptSections.errors,
        // The complete prompt is kept for the raw case record; it carries the
        // documentation paths of the Pi package, so only the validated
        // sections above go into the byte-compared reference.
        raw_system_prompt: session.systemPrompt ?? null,
        model_fallback_message: created.modelFallbackMessage ?? null,
    };

    return {session: observed, steps: stepResults, errors};
}

/// The two tool-dependent sections of a Pi system prompt: the "Available
/// tools" block and the "Guidelines" block.
///
/// The markers are checked against the pinned prompt template. A missing
/// marker or an unexpected line is reported as an extraction error; the
/// extraction never returns a null block quietly.
function extractPromptSections(prompt) {
    const result = {tool_block: null, guidelines_block: null, errors: []};
    if (typeof prompt !== "string") {
        result.errors.push("the system prompt is not a string");
        return result;
    }
    const toolMarker = "\nAvailable tools:\n";
    const toolAt = prompt.indexOf(toolMarker);
    if (toolAt < 0) {
        result.errors.push(`the system prompt has no ${JSON.stringify(toolMarker)} marker`);
        return result;
    }
    let toolStart = toolAt + toolMarker.length;
    if (prompt.startsWith("\n", toolStart)) toolStart += 1;
    const toolEnd = prompt.indexOf("\n\n", toolStart);
    const toolBlock = toolEnd < 0 ? prompt.slice(toolStart) : prompt.slice(toolStart, toolEnd);
    result.tool_block = toolBlock;
    for (const line of toolBlock.split("\n")) {
        if (line === "(none)") continue;
        if (!line.startsWith("- ")) {
            result.errors.push(`unexpected line in the tool block: ${JSON.stringify(line)}`);
        }
    }

    const guideMarker = "\nGuidelines:\n";
    const guideAt = prompt.indexOf(guideMarker, toolEnd < 0 ? toolStart : toolEnd);
    if (guideAt < 0) {
        result.errors.push(`the system prompt has no ${JSON.stringify(guideMarker)} marker`);
        return result;
    }
    let guideStart = guideAt + guideMarker.length;
    if (prompt.startsWith("\n", guideStart)) guideStart += 1;
    const guideEnd = prompt.indexOf("\n\n", guideStart);
    const guidelinesBlock = guideEnd < 0 ? prompt.slice(guideStart) : prompt.slice(guideStart, guideEnd);
    result.guidelines_block = guidelinesBlock;
    for (const line of guidelinesBlock.split("\n")) {
        if (!line.startsWith("- ")) {
            result.errors.push(`unexpected line in the guidelines block: ${JSON.stringify(line)}`);
        }
    }
    return result;
}
