import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { AsyncLocalStorage } from 'node:async_hooks';
import { registerHooks } from 'node:module';
import { resolve, join } from 'node:path';
import { pathToFileURL } from 'node:url';

export const root = resolve('.');
export const base = resolve('tools/ext_oracle');
export const sandbox = join(base, '.sandbox');
export const cwd = join(sandbox, 'cwd with space'); // a space makes the raw path and its file URL distinct
export const agentDir = join(sandbox, 'agent');
export const modules = resolve('.parity-notes/oracle/node_modules');
export const piRoot = join(modules, '@earendil-works/pi-coding-agent');
export const sha = value => createHash('sha256').update(value).digest('hex');
export const pi = async path => import(pathToFileURL(join(piRoot, 'dist', path)).href);
export const fixture = name => join(base, 'fixtures', name);
export const three = ['a', 'b', 'c'].map(id => fixture(`order-${id}.ts`));

const factoryScope = new AsyncLocalStorage();
export const loadWithTrace = (trace, fn) => factoryScope.run(trace, fn);
export function installFactoryObserver() {
  const symbol = Symbol.for('pi-extension-oracle.factory-v1');
  assert.equal(globalThis[symbol], undefined);
  globalThis[symbol] = (factory, api, path) => {
    const trace = factoryScope.getStore();
    assert.ok(trace, `extension loaded outside recording scope: ${path}`);
    const observed = observePublicAPI(api, path, trace);
    return trace.scope.run(path, () => trace.call('handler', { event: 'factory', order: 1 }, () => factory(observed)));
  };
  const loader = pathToFileURL(join(piRoot, 'dist/core/extensions/loader.js')).href;
  registerHooks({ load(url, context, nextLoad) {
    const result = nextLoad(url, context);
    if (url !== loader) return result;
    const source = typeof result.source === 'string' ? result.source : Buffer.from(result.source).toString('utf8');
    const seam = 'await factory(load.api);';
    assert.equal(source.split(seam).length, 2, 'Pi factory observer seam changed; refuse to run');
    // Observer-only in-memory insertion at loader.js:462. No file is changed, and no
    // loader/runner fold is copied or replaced. Hashes always cover the original files.
    return { ...result, source: source.replace(seam, `await globalThis[Symbol.for('pi-extension-oracle.factory-v1')](factory, load.api, extensionPath);`) };
  } });
}
function observePublicAPI(api, path, trace) {
  const counters = new Map();
  const proxy = (target, prefix) => {
    const cache = new Map();
    return new Proxy(target, { get(object, key, receiver) {
      const value = Reflect.get(object, key, receiver);
      if (key === 'events') {
        if (!cache.has(key)) cache.set(key, proxy(value, 'pi.events'));
        return cache.get(key);
      }
      if (typeof value !== 'function') return value;
      if (!cache.has(key)) cache.set(key, function (...args) {
        return trace.scope.run(path, () => trace.call('api', { method: `${prefix}.${String(key)}`, args: recordArgs(prefix, key, args) }, () => {
          // Observe handlers at registration, including registrations made after bind.
          let forwarded = args;
          if (prefix === 'pi' && key === 'on' && typeof args[1] === 'function') {
            const [event, handler] = args;
            const order = (counters.get(event) ?? 0) + 1; counters.set(event, order);
            forwarded = [event, wrapHandler(trace, { path }, event, order, handler)];
          } else if (prefix === 'pi' && key === 'registerCommand' && typeof args[1]?.handler === 'function') {
            const [name, options] = args;
            const original = options.handler;
            const handler = function (...values) { return trace.scope.run(path, () => trace.call('handler', { event: 'command', command: name, args: values[0] }, () => original.apply(this, values))); };
            handler.oracleWrappedCommand = true;
            forwarded = [name, { ...options, handler }];
          }
          return Reflect.apply(value, this, forwarded);
        }));
      });
      return cache.get(key);
    } });
  };
  return proxy(api, 'pi');
}

// Normalization is deliberately NOT a key sorter: payload and API argument key order survives.
export class Trace {
  records = [];
  ids = new Map();
  scope = new AsyncLocalStorage();
  observers = [];
  recorderErrors = [];
  constructor(name) { this.name = name; this.watchdog = startCaseWatchdog(name); }
  observe(promise, returned, threw) {
    const observer = promise.then(returned, threw);
    // These observers never replace a promise returned to Pi.
    this.observers.push(observer.catch(error => { this.recorderErrors.push(error); }));
  }
  async finish() {
    // Finite post-scenario drain only: agent_settled may precede a detached prompt's settlement.
    // Never insert this barrier into handler/dispatch execution.
    for (let round = 0; round < 16; round++) {
      const count = this.observers.length;
      await Promise.all(this.observers);
      assert.deepEqual(this.recorderErrors, [], `recorder failure in ${this.name}`);
      if (count === this.observers.length) { Object.freeze(this.records); clearCaseWatchdog(this); return; }
    }
    assert.fail(`unsettled observer chain in ${this.name}`);
  }
  trackId(value) {
    if (value && !this.ids.has(value)) this.ids.set(value, `$id${this.ids.size + 1}`);
  }
  // --- Extension-owned payload encoding ------------------------------------------------------
  // The bodies live in normalizeValue()/encodeRecord() at the bottom of this file so the recorded
  // stack line numbers of Trace.call, wrapHandler and the dispatch wrappers stay put
  // ("lib.mjs:139", "lib.mjs:193", "lib.mjs:273" appear in host-err's TUI output).
  //
  // ONE encoding is used inside opaque subtrees (the value of `details`/`data`, and the payload
  // arguments of pi.appendEntry / pi.sendMessage / pi.sendUserMessage, marked by recordArgs()).
  // It is a single left-to-right scan over the RAW value, longest token first: "${idN}" per
  // tracked id, "${CWD}" etc. for raw paths, "${CWD_URL}" etc. for complete pathToFileURL
  // strings, and "file://${CWD}" etc. for the distinct "file://" + raw path spelling; every other
  // "$" becomes "$$". Object keys and string Map keys go through the same encoder (a run-varying
  // key must be as stable as a value) and are defined with Object.defineProperty so an own
  // __proto__/constructor/toString key survives with the object's prototype untouched.
  //
  // Typed sentinels: $undefined, $function, $bigint, $number (NaN, ±Infinity, -0), $map, $set,
  // $circular, $error (name, message and enumerable own props, themselves encoded) and $aborted.
  // A shape that cannot be encoded unambiguously (symbol, non-plain prototype, symbol-keyed or
  // non-enumerable own props, sparse array) throws OpaqueEncodeError, which fails the run loudly
  // instead of degrading (no NaN->null, no Map->array, no Date->{}).
  //
  // Non-opaque substitution (the historical $idN/$CWD replacements and metadata-key stripping)
  // is frozen: the old groups' reference bytes depend on it.
  normalize(value, key = '', seen = new Set(), opaque = false) {
    return normalizeValue(this, value, key, seen, opaque);
  }
  add(t, data = {}) {
    const record = encodeRecord(this, { i: this.records.length, t, ext: this.scope.getStore() ?? '<host>', ...data });
    this.records.push(record);
    return record;
  }
  call(t, data, fn) {
    this.add(t, { ...data, phase: 'call' });
    try {
      const value = fn();
      if (value && typeof value.then === 'function') {
        this.add(t, { ...data, phase: 'await' });
        // Observe settlement, but return the ORIGINAL promise: no extra continuation/barrier
        // may be inserted into Pi's event loop by the recorder.
        this.observe(value, result => { this.add(t, { ...data, phase: 'return', result }); }, error => {
          this.add(t, { ...data, phase: 'throw', error: error instanceof Error ? error.message : String(error) });
        });
        return value;
      }
      this.add(t, { ...data, phase: 'return', result: value });
      return value;
    } catch (error) {
      this.add(t, { ...data, phase: 'throw', error: error instanceof Error ? error.message : String(error) });
      throw error;
    }
  }
}
export function instrumentActions(object, trace, prefix, names = Object.keys(object)) {
  for (const name of names) {
    if (typeof object[name] !== 'function' || object[name].oracleWrapped) continue;
    const original = object[name];
    const wrapped = function (...args) {
      return trace.call('api', { method: `${prefix}.${name}`, args }, () => original.apply(this, args));
    };
    wrapped.oracleWrapped = true;
    object[name] = wrapped;
  }
}
export async function recordingUI(trace, answers = {}) {
  // Same Theme implementation and built-in data, without initializing a TTY/theme watcher.
  const { Theme, loadThemeFromPath } = await pi('modes/interactive/theme/theme.js');
  // loadThemeFromPath comes from the same module, so one load keeps both bindings.
  const theme = loadThemeFromPath(join(piRoot, 'dist/modes/interactive/theme/dark.json'), 'truecolor');
  assert.ok(theme instanceof Theme);
  const ui = { theme };
  const defaults = { select: undefined, confirm: false, input: undefined, editor: undefined, custom: undefined,
    onTerminalInput: () => trace.add('ui', { method: 'onTerminalInput.unsubscribe' }), getEditorText: '', getAllThemes: [], getTheme: undefined, getToolsExpanded: false,
    setTheme: { success: false, error: 'Recording UI' } };
  const asyncMethods = ['select', 'confirm', 'input', 'editor', 'custom'];
  for (const method of [...asyncMethods, 'notify', 'onTerminalInput', 'setStatus', 'setWorkingMessage', 'setWorkingVisible', 'setWorkingIndicator', 'setHiddenThinkingLabel', 'setWidget', 'setFooter', 'setHeader', 'setTitle', 'setEditorText', 'pasteToEditor', 'getEditorText', 'addAutocompleteProvider', 'setEditorComponent', 'getEditorComponent', 'getAllThemes', 'getTheme', 'setTheme', 'getToolsExpanded', 'setToolsExpanded']) {
    ui[method] = (...args) => trace.call('ui', { method, args }, () => {
      const value = Object.hasOwn(answers, method) ? answers[method] : defaults[method];
      return asyncMethods.includes(method) ? Promise.resolve(value) : value;
    });
  }
  return ui;
}
function wrapHandler(trace, ext, event, order, original) {
  const wrapped = function (...args) {
    trace.add('handler', { ext: ext.path, event, order, phase: 'call', before: args[0] });
    const ctx = args.at(-1);
    if (ctx && typeof ctx === 'object') instrumentActions(ctx, trace, 'ctx', Object.keys(ctx).filter(k => Object.getOwnPropertyDescriptor(ctx, k)?.value instanceof Function));
    let result;
    try { result = trace.scope.run(ext.path, () => original.apply(this, args)); }
    catch (error) {
      trace.add('handler', { ext: ext.path, event, order, phase: 'throw', after: args[0], error: error instanceof Error ? error.message : String(error) });
      throw error;
    }
    const finish = value => {
      trace.add('handler', { ext: ext.path, event, order, phase: 'return', result: value, after: args[0] });
      return value;
    };
    if (result && typeof result.then === 'function') {
      trace.add('handler', { ext: ext.path, event, order, phase: 'await' });
      trace.observe(result, finish, error => {
        trace.add('handler', { ext: ext.path, event, order, phase: 'throw', after: args[0], error: error instanceof Error ? error.message : String(error) });
      });
      return result;
    }
    return finish(result);
  };
  wrapped.oracleWrappedHandler = true;
  return wrapped;
}
const observedTools = new WeakSet();
function observeTools(ext, trace) {
  for (const tool of ext.tools.values()) {
    if (observedTools.has(tool)) continue;
    observedTools.add(tool);
    trace.add('state', { ext: ext.path, operation: 'tool_registered', definition: tool.definition });
    const original = tool.definition.execute;
    tool.definition.execute = (...args) => trace.scope.run(ext.path, () => trace.call('api', { ext: ext.path, method: `tool.execute:${tool.definition.name}`, args: args.slice(0, 2) }, () => original(...args)));
  }
}
export function instrumentExtensions(result, trace) {
  for (const ext of result.extensions) {
    trace.add('state', { operation: 'extension_loaded', path: ext.path, handlers: [...ext.handlers].map(([event, hs]) => ({ event, count: hs.length })), flags: [...ext.flags.values()] });
    for (const [event, handlers] of ext.handlers) {
      ext.handlers.set(event, handlers.map((handler, index) => handler.oracleWrappedHandler ? handler : wrapHandler(trace, ext, event, index + 1, handler)));
    }
    observeTools(ext, trace);
    for (const command of ext.commands.values()) {
      if (command.handler.oracleWrappedCommand) continue;
      const original = command.handler;
      command.handler = (args, ctx) => trace.scope.run(ext.path, () => trace.call('handler', { ext: ext.path, event: 'command', command: command.name, args }, () => original(args, ctx)));
    }
  }
  for (const error of result.errors) trace.add('err', { source: 'loader', ...error });
  return result;
}
export function instrumentRunner(runner, trace) {
  const noUIObservers = new WeakMap();
  const decorated = new WeakSet();
  const decorate = ctx => {
    if (decorated.has(ctx)) return ctx;
    decorated.add(ctx);
    instrumentActions(ctx, trace, 'ctx', Object.keys(ctx).filter(k => Object.getOwnPropertyDescriptor(ctx, k)?.value instanceof Function));
    const descriptor = Object.getOwnPropertyDescriptor(ctx, 'ui');
    if (descriptor?.get) Object.defineProperty(ctx, 'ui', { ...descriptor, get() {
      const ui = descriptor.get.call(this); // Preserve the real stale-context check.
      if (runner.hasUI()) return ui; // Recording UI already observes its methods.
      if (!noUIObservers.has(ui)) {
        const methods = new Map();
        noUIObservers.set(ui, new Proxy(ui, { get(target, key, receiver) {
          const value = Reflect.get(target, key, receiver);
          if (typeof value !== 'function') return value;
          if (!methods.has(key)) methods.set(key, function (...args) {
            return trace.call('ui', { method: String(key), args }, () => Reflect.apply(value, this, args));
          });
          return methods.get(key);
        } }));
      }
      return noUIObservers.get(ui); // Never replace runner.uiContext or change hasUI().
    } });
    return ctx;
  };
  const create = runner.createContext.bind(runner);
  runner.createContext = () => decorate(create());
  const command = runner.createCommandContext.bind(runner);
  runner.createCommandContext = () => decorate(command());
  // Instrument actual dispatch methods, including nested/detached dispatches. Do not implement folds.
  for (const name of ['emit', 'emitMessageEnd', 'emitToolResult', 'emitToolCall', 'emitUserBash', 'emitContext', 'emitBeforeProviderRequest', 'emitBeforeProviderHeaders', 'emitBeforeAgentStart', 'emitResourcesDiscover', 'emitInput']) {
    const original = runner[name].bind(runner);
    runner[name] = (...args) => trace.call('event', { method: name, event: name === 'emit' ? args[0].type : name, args }, () => original(...args));
  }
  const refreshTools = runner.runtime.refreshTools;
  runner.runtime.refreshTools = (...args) => {
    for (const ext of runner.extensions) observeTools(ext, trace);
    return refreshTools(...args);
  };
  const setActiveTools = runner.runtime.setActiveTools;
  runner.runtime.setActiveTools = (...args) => {
    const result = setActiveTools(...args);
    trace.add('state', { operation: 'active_tools', names: runner.runtime.getActiveTools() });
    return result;
  };
}
export function recordSession(manager, trace) {
  trace.trackId(manager.getSessionId());
  for (const entry of manager.getEntries()) trace.trackId(entry.id);
  for (const name of ['appendMessage', 'appendCustomEntry', 'appendCustomMessageEntry', 'appendModelChange', 'appendThinkingLevelChange', 'appendSessionInfo', 'appendLabelChange', 'appendCompaction']) {
    const original = manager[name].bind(manager);
    manager[name] = (...args) => {
      const id = original(...args);
      trace.trackId(id);
      trace.add('entry', { method: name, entry: manager.getEntry(id) });
      return id;
    };
  }
  return manager;
}
export async function recordingBus(trace) {
  const { createEventBus } = await pi('core/event-bus.js');
  const bus = createEventBus(); // The real EventEmitter/safeHandler implementation, not a replacement.
  const on = bus.on;
  let order = 0;
  bus.on = (channel, handler) => trace.call('api', { method: 'EventBus.on', args: [channel, handler] }, () => {
    const registration = ++order;
    const off = on(channel, data => trace.call('handler', { event: `bus:${channel}`, order: registration, args: [data] }, () => handler(data)));
    return () => trace.call('api', { method: 'EventBus.off', args: [channel], order: registration }, off);
  });
  instrumentActions(bus, trace, 'EventBus', ['emit', 'clear']);
  return bus;
}
export async function l1(trace, { paths = three, plans = {}, mode = 'print', ui = false, uiAnswers = {}, onError, providerActions } = {}) {
  trace.add('state', { operation: 'L1.setup', input: { paths, plans, mode, ui } });
  const { createExtensionRuntime, loadExtensions } = await pi('core/extensions/loader.js');
  const { ExtensionRunner } = await pi('core/extensions/runner.js');
  const { SessionManager } = await pi('core/session-manager.js');
  const runtime = createExtensionRuntime();
  for (const id of ['a', 'b', 'c']) runtime.flagValues.set(`oracle-${id}`, JSON.stringify(plans[id] ?? {}));
  const bus = await recordingBus(trace);
  const loaded = instrumentExtensions(await loadWithTrace(trace, () => loadExtensions(paths, cwd, bus, runtime)), trace);
  const manager = recordSession(SessionManager.inMemory(cwd), trace);
  const runner = new ExtensionRunner(loaded.extensions, runtime, cwd, manager, {});
  runner.onError(error => { trace.add('err', { source: 'runner', ...error }); onError?.(error); });
  if (runtime.pendingProviderRegistrations.length) trace.add('state', { operation: 'providers_pending', registrations: runtime.pendingProviderRegistrations });
  let active = ['read', 'bash'];
  let model = modelDefinition();
  runner.bindCore({
    sendMessage: () => {}, sendUserMessage: () => {},
    appendEntry: (type, data) => manager.appendCustomEntry(type, data),
    setSessionName: name => manager.appendSessionInfo(name), getSessionName: () => manager.getSessionName(), setLabel: () => {},
    getActiveTools: () => active, getAllTools: () => runner.getAllRegisteredTools(),
    setActiveTools: names => { active = names; }, refreshTools: () => {}, getCommands: () => runner.getRegisteredCommands(),
    setModel: async next => { const previousModel = model; model = next; await runner.emit({ type: 'model_select', model, previousModel, source: 'set' }); return true; },
    getThinkingLevel: () => 'off', setThinkingLevel: () => {},
  }, { getModel: () => model, getScopedModels: () => [], isIdle: () => true, isProjectTrusted: () => true, getSignal: () => undefined,
    abort: () => {}, hasPendingMessages: () => false, shutdown: () => {}, getContextUsage: () => undefined,
    compact: () => {}, getSystemPrompt: () => 'system' }, providerActions);
  runner.setUIContext(ui ? await recordingUI(trace, uiAnswers) : undefined, mode);
  instrumentRunner(runner, trace);
  return { runner, loaded, runtime, manager, bus, dispose: () => runner.invalidate() };
}
export function modelDefinition(id = 'scripted') {
  return { id, name: id, provider: 'oracle', api: 'oracle', baseUrl: 'https://oracle.invalid', reasoning: false,
    input: ['text'], contextWindow: 128000, maxTokens: 1024, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
}
export async function l2(trace, options = {}) {
  trace.add('state', { operation: 'L2.setup', input: { paths: options.paths ?? [fixture('session.ts')], flags: options.flags ?? {}, script: options.script ?? [{ text: 'answer' }], tools: options.tools, noTools: options.noTools, excludeTools: options.excludeTools, mode: options.mode ?? 'tui', ui: options.ui !== false, sessionStartEvent: options.sessionStartEvent,
    // Only recorded when a case actually sets it, so every L2 case's input matches what it passed.
    ...(options.retry ? { retry: options.retry } : {}) } });
  const { createAgentSession } = await pi('core/sdk.js');
  const { SessionManager } = await pi('core/session-manager.js');
  const { SettingsManager } = await pi('core/settings-manager.js');
  const { DefaultResourceLoader } = await pi('core/resource-loader.js');
  const manager = recordSession(options.manager ?? SessionManager.inMemory(cwd), trace);
  // Only a scenario that measures agent-turn auto-retry overrides `retry`; it must always set
  // `baseDelayMs` because the backoff sleep is advanced with node:test mock timers, never waited.
  const settings = SettingsManager.inMemory({ compaction: { enabled: false }, retry: options.retry ?? { enabled: false }, providerRetry: { maxRetries: 0 }, defaultTools: [] });
  const bus = await recordingBus(trace);
  const loader = new DefaultResourceLoader({ cwd, agentDir, settingsManager: settings, eventBus: bus,
    additionalExtensionPaths: options.paths ?? [fixture('session.ts')], noExtensions: true, noSkills: true, noPromptTemplates: true, noThemes: true, noContextFiles: true,
    systemPromptOverride: () => 'Oracle system prompt.', extensionsOverride: loaded => instrumentExtensions(loaded, trace) });
  const reload = loader.reload.bind(loader);
  loader.reload = (...args) => loadWithTrace(trace, () => reload(...args));
  await loader.reload();
  for (const [key, value] of Object.entries(options.flags ?? {})) loader.getExtensions().runtime.flagValues.set(key, value);
  const model = modelDefinition();
  let cursor = 0;
  const script = options.script ?? [{ text: 'answer' }];
  // Counted outside Pi's callbacks: a throw inside the transport can be caught by the agent loop and
  // turned into a model-visible error message, which would otherwise hide a script overrun.
  let overruns = 0;
  const gates = new Map(script.filter(step => step.pause).map(step => [step.pause, { reached: Promise.withResolvers(), resume: Promise.withResolvers() }]));
  const streamSimple = async (currentModel, context, streamOptions) => {
    if (cursor >= script.length) { overruns++; throw new Error(`script exhausted in ${trace.name}`); }
    const step = script[cursor++];
    trace.add('req', { phase: 'context', model: currentModel, context, options: { timeoutMs: streamOptions.timeoutMs, maxRetries: streamOptions.maxRetries, transport: streamOptions.transport } });
    const headers = await streamOptions.transformHeaders({ 'x-scripted': 'yes' });
    let payload = { model: currentModel.id, messages: structuredClone(context.messages), tools: context.tools?.map(t => ({ name: t.name, description: t.description, parameters: t.parameters })) };
    trace.add('req', { phase: 'before_provider_request', headers, payload });
    payload = await streamOptions.onPayload(payload, currentModel);
    trace.add('req', { phase: 'after_before_provider_request', headers, payload });
    await streamOptions.onResponse({ status: 200, headers: { 'x-oracle': 'scripted' } }, currentModel);
    // Two gate positions. Without `at` the gate is before the stream exists (established behavior of
    // the accepted cases: the request has been sent, no assistant event yet). With
    // `at: 'assistant_start' | 'assistant_update'` the gate is INSIDE the stream, so the assistant
    // message_start/message_update has already been dispatched when it is reached.
    const inStream = step.pause !== undefined && step.at !== undefined;
    const pause = async stage => {
      trace.add('state', { operation: 'script.pause', name: step.pause, ...(stage === undefined ? {} : { stage }) });
      gates.get(step.pause).reached.resolve();
      await gates.get(step.pause).resume.promise;
    };
    if (step.pause && !inStream) await pause(undefined);
    const content = step.error ? [] : step.calls ? step.calls.map((call, i) => ({ type: 'toolCall', id: `call-${cursor}-${i + 1}`, name: call.name, arguments: call.args ?? {} })) : [{ type: 'text', text: step.text ?? 'answer' }];
    // `usage` stays all-zero unless a step supplies one, so existing traces keep their literal bytes.
    const usage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 }, ...(step.usage ?? {}) };
    // A provider failure is the assistant message pi-ai produces: start (no error yet) then an
    // `error` event whose result is the same message with stopReason/errorMessage set.
    const message = { role: 'assistant', content, api: 'oracle', provider: 'oracle', model: currentModel.id,
      usage, stopReason: step.error ? 'error' : step.calls ? 'toolUse' : 'stop', ...(step.error ? { errorMessage: step.error } : {}), timestamp: Date.now() };
    const startPartial = step.error
      ? { role: 'assistant', content: [], api: 'oracle', provider: 'oracle', model: currentModel.id, usage, stopReason: 'stop', timestamp: message.timestamp }
      : { ...message, content: [] };
    return {
      async *[Symbol.asyncIterator]() {
        yield { type: 'start', partial: startPartial };
        if (inStream && step.at === 'assistant_start') await pause('assistant_start');
        if (step.error) yield { type: 'error', reason: message.stopReason, error: message };
        else {
          if (!step.calls) {
            yield { type: 'text_delta', contentIndex: 0, delta: step.text ?? 'answer', partial: message };
            if (inStream && step.at === 'assistant_update') await pause('assistant_update');
          }
          yield { type: 'done', reason: message.stopReason, message };
        }
      },
      result: async () => message,
    };
  };
  // Only the provider/model transport and credentials are stubs. The SDK installs the real hooks.
  const modelRuntime = {
    getModel: (provider, id) => provider === 'oracle' ? modelDefinition(id) : undefined,
    hasConfiguredAuth: () => true, checkAuth: async () => ({ type: 'api_key' }),
    getAuth: async () => ({ auth: { apiKey: 'oracle-not-a-secret' } }), isUsingOAuth: () => false,
    getAvailableSnapshot: () => [model], getModels: () => [model], getProviders: () => [], getError: () => undefined,
    streamSimple,
  };
  const result = await createAgentSession({ cwd, agentDir, model, modelRuntime, settingsManager: settings, resourceLoader: loader, sessionManager: manager,
    tools: options.tools, noTools: options.noTools, excludeTools: options.excludeTools, thinkingLevel: 'off', sessionStartEvent: options.sessionStartEvent });
  const { session } = result;
  instrumentActions(session, trace, 'AgentSession', ['prompt', 'setModel', 'reload', 'waitForIdle', 'setActiveToolsByName', 'dispose']);
  const attach = () => {
    if (session.extensionRunner.oracleInstrumented) return;
    instrumentRunner(session.extensionRunner, trace);
    session.extensionRunner.oracleInstrumented = true;
  };
  attach();
  session.subscribe(event => trace.add(event.type === 'entry_appended' ? 'state' : 'msg', { event }));
  const bindings = { mode: options.mode ?? 'tui', uiContext: options.ui === false ? undefined : await recordingUI(trace, options.uiAnswers),
    onError: error => trace.add('err', { source: 'runner', ...error }),
    commandContextActions: options.commandContextActions };
  if (options.bind !== false) await session.bindExtensions(bindings);
  return { ...result, loader, manager, settings, modelRuntime, attach, bindings, bus,
    reached: name => gates.get(name).reached.promise,
    resume: name => { trace.add('state', { operation: 'script.resume', name }); gates.get(name).resume.resolve(); },
    // Queueing watcher for session events (e.g. auto_retry_start): it never replaces a listener and
    // never adds a dispatch barrier, so Pi's own order is what gets recorded.
    watch: type => { const queue = [], waiters = []; const off = session.subscribe(event => { if (event.type !== type) return; const waiter = waiters.shift(); if (waiter) waiter(event); else queue.push(event); }); return { off, next: () => queue.length > 0 ? Promise.resolve(queue.shift()) : new Promise(resolve => waiters.push(resolve)) }; },
    assertConsumed: () => { assert.equal(overruns, 0, `script overrun in ${trace.name}`); assert.equal(cursor, script.length); },
    state: label => trace.add('state', { label, activeTools: session.getActiveToolNames(), isIdle: session.isIdle, isStreaming: session.isStreaming, entries: manager.getEntries(), messages: session.messages }),
    dispose: () => session.dispose() };
}
export function manifest(directory, prefix = '') {
  const files = [];
  for (const entry of readdirSync(directory, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name, 'en'))) {
    if (entry.name === 'bundle') continue; // Never inspect/read dist/bundle.
    const path = join(directory, entry.name), name = prefix + entry.name;
    if (entry.isDirectory()) files.push(...manifest(path, name + '/'));
    else if (entry.isFile()) files.push({ path: name, sha256: sha(readFileSync(path)) });
  }
  return files;
}
export const same = (actual, expected) => assert.deepEqual(actual, expected);
export const returns = (trace, event) => trace.records.filter(r => r.t === 'event' && r.phase === 'return' && r.event === event).map(r => r.result);

// Real process timers, captured when this module is evaluated. harness.mjs imports it before it calls
// node:test's mock.timers.enable, so these are the unmocked functions: the per-case watchdog below
// never advances mocked time, never touches Pi and records nothing. It is deliberately NOT unref'd:
// an unref'd timer does not keep the event loop alive, so a stalled case dies first with Node's
// "unsettled top-level await" (exit 13) and the watchdog could never name the stall. It is always
// cleared when the case finishes, so it cannot delay a successful run.
export const realTimers = { setTimeout: globalThis.setTimeout, clearTimeout: globalThis.clearTimeout };
const CASE_WATCHDOG_MS = 30000;
function startCaseWatchdog(name) {
  return realTimers.setTimeout(() => {
    assert.fail(`case watchdog: ${name} did not complete within ${CASE_WATCHDOG_MS} ms (stalled prompt, unguarded wait or circular gate)`);
  }, CASE_WATCHDOG_MS);
}
function clearCaseWatchdog(trace) { realTimers.clearTimeout(trace.watchdog); trace.watchdog = undefined; }

// --- Extension-owned payload encoding (the ONE encoding used inside opaque subtrees) ------------
// Outside an opaque subtree the historical substitutions are untouched (old reference bytes hold).
// Inside one (the value of `details`/`data`, and the API arguments that are payloads) the recording
// is a single tokenizing pass over the RAW value, so a "$" in the checkout path or session id can
// never prevent a match:
//   * a recognized raw value becomes a DELIMITED token, longest-first: "${id1}", "${CWD}",
//     `${CWD_URL}` (the complete file URL) and "file://${CWD}" ("file://" + the raw path) are DISTINCT
//     tokens, so an encoded path and its URL form can never collide, and "${id1}" + a literal "1" is
//     "${id1}1", never "${id11}";
//   * every other "$" becomes "$$", so no literal payload text can spell a token;
//   * object KEYS and string Map keys go through the SAME encoder (they may be run-varying ids/paths);
//   * sentinels are "$"-keyed objects: {"$undefined":true}, {"$function":true}, {"$bigint":"..."},
//     {"$number":"NaN"|"Infinity"|"-Infinity"|"-0"}, {"$map":[[k,v],...]}, {"$set":[...]},
//     {"$circular":true}, {"$error":{name,message,...own props}}, {"$aborted":bool};
//   * anything else that JSON cannot carry losslessly (symbols, other prototypes, symbol keys,
//     non-enumerable own props, sparse arrays) throws OpaqueEncodeError instead of degrading.
export class OpaqueArg { constructor(value) { this.value = value; } }
class OpaqueEncodeError extends Error {
  constructor(detail) { super(`opaque payload cannot be encoded unambiguously: ${detail}`); this.name = 'OpaqueEncodeError'; }
}
const label = key => (key === '' ? 'the payload root' : `key ${JSON.stringify(String(key))}`);
const OPAQUE_ARG_POSITIONS = { appendEntry: [1], sendMessage: [0], sendUserMessage: [0] };
function recordArgs(prefix, key, args) {
  const positions = prefix === 'pi' ? OPAQUE_ARG_POSITIONS[String(key)] : undefined;
  return positions ? args.map((argument, index) => (positions.includes(index) ? new OpaqueArg(argument) : argument)) : args;
}
function defineKey(object, key, value) { Object.defineProperty(object, key, { value, writable: true, enumerable: true, configurable: true }); }
function opaqueString(text, ids) {
  const tokens = [];
  for (const [path, name] of [[cwd, 'CWD'], [agentDir, 'AGENT'], [sandbox, 'TMP'], [modules, 'MODULES'], [root, 'WORKTREE']]) {
    // The URL form first: pathToFileURL percent-encodes characters (e.g. spaces), so when the two
    // differ the URL token is the longer, more specific match; when they are equal only one token exists.
    tokens.push([pathToFileURL(path).href, '${' + name + '_URL}'], ['file://' + path, 'file://${' + name + '}'], [path, '${' + name + '}']);
  }
  for (const [id, token] of ids) tokens.push([id, '${' + token.slice(1) + '}']); // every tracked id, not only UUID-shaped ones
  tokens.sort((a, b) => b[0].length - a[0].length);
  let out = '', index = 0;
  while (index < text.length) {
    const match = tokens.find(([raw]) => text.startsWith(raw, index));
    if (match) { out += match[1]; index += match[0].length; continue; }
    out += text[index] === '$' ? '$$' : text[index];
    index += 1;
  }
  return out;
}

// The bodies of Trace.normalize and Trace.add live here so the recorded stack line numbers of
// Trace.call / wrapHandler / the dispatch wrappers do not move (see the comment above Trace.normalize).
function normalizeValue(trace, value, key = '', seen = new Set(), opaque = false) {
  if (value === undefined) return { $undefined: true };
  if (typeof value === 'function') return opaque ? { $function: true } : '<function>';
  if (typeof value === 'bigint') return { $bigint: String(value) };
  if (typeof value === 'string') {
    if (opaque) return opaqueString(value, trace.ids); // one tokenizing pass, raw match first (see opaqueString)
    if (trace.ids.has(value) && /^(id|parentId|sessionId|leafId|firstKeptEntryId)$/.test(key)) return trace.ids.get(value);
    if (value.startsWith(sandbox)) for (const [id, token] of trace.ids) if (id.length === 36) value = value.split(id).join(token); // session filenames carry the session UUID
    for (const [path, token] of [[cwd, '$CWD'], [agentDir, '$AGENT'], [sandbox, '$TMP'], [modules, '$MODULES'], [root, '$WORKTREE']]) value = value.split(pathToFileURL(path).href).join(`file://${token}`).split(path).join(token);
    return value;
  }
  if (value instanceof OpaqueArg) return normalizeValue(trace, value.value, key, seen, true);
  if (opaque && typeof value === 'number') {
    // JSON would turn every one of these into the same "null"/"0" text; keep them distinct.
    if (Number.isNaN(value)) return { $number: 'NaN' };
    if (value === Infinity) return { $number: 'Infinity' };
    if (value === -Infinity) return { $number: '-Infinity' };
    if (Object.is(value, -0)) return { $number: '-0' };
    return value;
  }
  if (opaque && typeof value === 'symbol') throw new OpaqueEncodeError(`symbol value under ${label(key)} has no unambiguous JSON form`);
  if (!value || typeof value !== 'object') return value;
  if (value instanceof Error) return opaque ? (seen.has(value) ? { $circular: true } : opaqueErrorValue(trace, value, key, seen)) : { name: value.name, message: value.message };
  if (value instanceof AbortSignal) return opaque ? { $aborted: value.aborted } : { aborted: value.aborted };
  if (seen.has(value)) return opaque ? { $circular: true } : '<circular>';
  seen = new Set(seen).add(value);
  if (Array.isArray(value)) {
    if (opaque && Object.keys(value).length !== value.length) throw new OpaqueEncodeError(`array under ${label(key)} has holes or non-index own properties`);
    return value.map(v => normalizeValue(trace, v, '', seen, opaque));
  }
  if (value instanceof Map) {
    return opaque ? { $map: [...value].map(([k, v]) => [normalizeValue(trace, k, '', seen, true), normalizeValue(trace, v, '', seen, true)]) }
      : [...value].map(([k, v]) => [k, normalizeValue(trace, v, k, seen, false)]); // non-opaque bytes are frozen
  }
  if (opaque && value instanceof Set) return { $set: [...value].map(v => normalizeValue(trace, v, '', seen, true)) };
  if (opaque) {
    const prototype = Object.getPrototypeOf(value);
    if (prototype !== Object.prototype && prototype !== null) throw new OpaqueEncodeError(`unsupported object ${Object.prototype.toString.call(value)} under ${label(key)} (prototype ${prototype?.constructor?.name ?? 'null'})`);
    if (Object.getOwnPropertySymbols(value).length !== 0) throw new OpaqueEncodeError(`object under ${label(key)} has symbol-keyed properties`);
    if (Object.getOwnPropertyNames(value).length !== Object.keys(value).length) throw new OpaqueEncodeError(`object under ${label(key)} has non-enumerable own properties`);
  }
  const result = {};
  for (const [k, v] of Object.entries(value)) {
    if (!opaque && ['timestamp', 'startTimestamp', 'stack'].includes(k)) continue; // host metadata only; extension payloads keep their keys
    // Keys go through the SAME encoding as values, so a run-varying key is as stable as a value.
    defineKey(result, opaque ? opaqueString(k, trace.ids) : k, normalizeValue(trace, v, k, seen, opaque || k === 'details' || k === 'data')); // defineKey: an own __proto__ key must never hit the setter
  }
  return result;
}
function opaqueErrorValue(trace, error, key, seen) {
  const result = { name: opaqueString(error.name ?? 'Error', trace.ids), message: opaqueString(error.message ?? '', trace.ids) };
  const nested = new Set(seen).add(error); // a self-referencing enumerable prop must be $circular, not infinite
  for (const [k, v] of Object.entries(error)) defineKey(result, opaqueString(k, trace.ids), normalizeValue(trace, v, k, nested, true)); // enumerable own props are payload too
  return { $error: result };
}
function encodeRecord(trace, data) {
  try { return normalizeValue(trace, data); }
  catch (error) {
    // A payload the encoder cannot reproduce unambiguously must fail the run, never degrade silently.
    // Pi may catch an exception thrown through a callback, so also remember it for finish().
    trace.recorderErrors.push(error);
    throw error;
  }
}
