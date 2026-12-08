import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { l1, l2, three, fixture, pi, cwd, agentDir, sandbox, same, modelDefinition } from './lib.mjs';
import { renderErrors } from './modes.mjs';
export const scenarios = [];
function add(group, id, layer, input, run) { scenarios.push({ group, id, layer, input, run }); }
const events = ['session_start', 'session_shutdown', 'session_before_switch', 'session_before_fork', 'session_before_compact', 'session_compact', 'session_compact_failed', 'session_before_tree', 'session_tree', 'session_info_changed', 'thinking_level_select', 'ui_prompt_start', 'ui_prompt_end', 'resources_discover', 'input', 'before_agent_start', 'agent_start', 'agent_end', 'agent_settled', 'turn_start', 'turn_end', 'message_start', 'message_update', 'message_end', 'tool_execution_start', 'tool_execution_update', 'tool_execution_end', 'context', 'before_provider_headers', 'before_provider_request', 'after_provider_response', 'tool_call', 'tool_result', 'model_select', 'user_bash', 'project_trust'];
function sample(type) {
  if (type === 'context') return [{ role: 'user', content: 'hello' }];
  if (type === 'before_provider_request') return { nested: { value: 'original' }, z: 1, a: 2 };
  if (type === 'before_provider_headers') return { 'x-original': 'yes' };
  if (type === 'message_end') return { type, message: { role: 'user', content: 'hello' } };
  if (type === 'tool_call') return { type, toolName: 'echo', toolCallId: 'call-1', input: { value: 'original' } };
  if (type === 'tool_result') return { type, toolName: 'echo', toolCallId: 'call-1', input: {}, content: [{ type: 'text', text: 'original' }], details: { value: 'original' }, isError: false };
  return { type, reason: 'new' };
}
async function dispatch(host, type, value = sample(type)) {
  const r = host.runner;
  switch (type) {
    case 'context': return r.emitContext(value);
    case 'before_provider_request': return r.emitBeforeProviderRequest(value);
    case 'before_provider_headers': return r.emitBeforeProviderHeaders(value);
    case 'before_agent_start': return r.emitBeforeAgentStart('prompt', undefined, 'system', { cwd });
    case 'resources_discover': return r.emitResourcesDiscover(cwd, 'startup');
    case 'input': return r.emitInput('hello', undefined, 'interactive');
    case 'message_end': return r.emitMessageEnd(value);
    case 'tool_call': return r.emitToolCall(value);
    case 'tool_result': return r.emitToolResult(value);
    case 'user_bash': return r.emitUserBash(value);
    case 'project_trust': {
      const { emitProjectTrustEvent } = await pi('core/extensions/runner.js');
      const result = await emitProjectTrustEvent(host.loaded, { type, cwd }, {});
      host.trace?.add('state', { operation: 'project_trust', result });
      return result;
    }
    default: return r.emit(value);
  }
}
const calls = (t, event) => t.records.filter(r => r.t === 'handler' && r.phase === 'call' && r.event === event);
const plan = (event, first, second = {}) => ({ [event]: [first, second] });
for (const event of events) {
  add('host-order', `ordered-${event}`, 'L1', { event, paths: three, handlersPerExtension: 2, asyncHandler: 'a:2' }, async trace => {
    const host = await l1(trace, { plans: { a: plan(event, {}, { async: true }) } });
    await dispatch(host, event);
    same(calls(trace, event).map(c => [c.ext.split('/').at(-1), c.order]), ['a', 'b', 'c'].flatMap(id => [[`order-${id}.ts`, 1], [`order-${id}.ts`, 2]]));
    assert.ok(trace.records.some(r => r.t === 'handler' && r.event === event && r.phase === 'await'));
    host.dispose();
  });
}
for (const event of ['session_before_switch', 'session_before_fork', 'session_before_compact', 'session_before_tree', 'tool_call', 'input', 'user_bash', 'project_trust']) {
  const result = event === 'tool_call' ? { block: true, reason: 'blocked', terminate: true } : event === 'input' ? { action: 'handled' } : event === 'user_bash' ? { result: { stdout: 'intercepted', stderr: '', code: 0, killed: false } } : event === 'project_trust' ? { trusted: 'no' } : { cancel: true };
  add('host-order', `short-circuit-${event}`, 'L1', { event, result }, async trace => {
    const host = await l1(trace, { plans: { b: plan(event, { result }) } });
    const actual = await dispatch(host, event);
    same(actual, event === 'project_trust' ? { result, errors: [] } : result);
    same(calls(trace, event).length, 3);
    trace.add('state', { result: actual });
    host.dispose();
  });
}
add('host-order', 'session-before-last-truthy', 'L1', {}, async trace => {
  const host = await l1(trace, { plans: { a: plan('session_before_tree', { result: { marker: 'first' } }), c: plan('session_before_tree', { result: { marker: 'last' } }) } });
  same(await host.runner.emit({ type: 'session_before_tree' }), { marker: 'last' }); host.dispose();
});
add('host-order', 'hasHandlers-empty', 'L1', { paths: [] }, async trace => {
  const host = await l1(trace, { paths: [] });
  trace.add('state', { hasInput: host.runner.hasHandlers('input'), hasContext: host.runner.hasHandlers('context') });
  same(host.runner.hasHandlers('context'), false); same(await host.runner.emitContext([]), []); host.dispose();
});

for (const event of events) {
  add('host-err', `throw-${event}`, 'L1', { event, message: `failed:${event}` }, async trace => {
    const errors = [];
    const host = await l1(trace, { plans: { a: plan(event, { throw: `failed:${event}`, async: true }) }, onError: e => errors.push(e) });
    if (event === 'tool_call') { await assert.rejects(dispatch(host, event), { message: `failed:${event}` }); same(errors.length, 0); same(calls(trace, event).length, 1); }
    else {
      const result = await dispatch(host, event);
      if (event === 'project_trust') { same(result.errors[0].error, `failed:${event}`); trace.add('err', { source: 'project_trust', ...result.errors[0] }); }
      else same(errors.map(e => e.error), [`failed:${event}`]);
      same(calls(trace, event).length, 6);
    }
    host.dispose();
  });
}
for (const mode of ['print', 'json', 'rpc', 'tui']) {
  add('host-err', `reported-texts-${mode}`, 'L1 + real mode sink', { mode }, async trace => {
    const errors = [];
    const host = await l1(trace, { mode, ui: mode === 'tui' || mode === 'rpc', plans: {
      a: { session_start: [{ throw: 'synchronous error' }, { throw: 'async error', async: true }], message_end: [{ result: { message: { role: 'assistant', content: [] } } }], input: [{ throw: 'non-Error text', nonError: true }] },
    }, onError: e => errors.push(e) });
    await host.runner.emit({ type: 'session_start', reason: 'startup' });
    await dispatch(host, 'message_end'); await dispatch(host, 'input');
    same(errors.map(e => e.error), ['synchronous error', 'async error', 'message_end handlers must return a message with the same role', 'non-Error text']);
    await renderErrors(mode, trace, errors); host.dispose();
  });
}
for (const mode of ['print', 'json', 'rpc', 'tui']) {
  add('host-err', `command-and-send-errors-${mode}`, 'L2 + real mode sink', { mode }, async trace => {
    const host = await l2(trace, { mode, ui: mode === 'rpc' || mode === 'tui', flags: { 'oracle-behavior': 'user-stream-error' }, script: [{ text: 'answer' }] });
    await host.session.prompt('/boom'); await host.session.prompt('/bad-custom'); await host.session.prompt('stream'); host.assertConsumed();
    const errors = trace.records.filter(r => r.t === 'err' && r.source === 'runner');
    same(errors.map(e => [e.extensionPath, e.event, e.error]), [
      ['command:boom', 'command', 'command exploded'],
      ['<runtime>', 'send_message', "Cannot read properties of null (reading 'customType')"],
      ['<runtime>', 'send_user_message', "Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message."],
    ]);
    await renderErrors(mode, trace, errors); host.dispose();
  });
}
add('host-err', 'provider-queued-and-direct-errors', 'L1', {}, async trace => {
  const host = await l1(trace, { paths: [fixture('provider.ts')], providerActions: {
    registerProvider: (name, config) => trace.call('api', { method: 'providerActions.registerProvider', args: [name, config] }, () => { throw new Error(`rejected:${name}`); }),
  } });
  same(host.runtime.pendingProviderRegistrations, []);
  await host.runner.emit({ type: 'session_start', reason: 'startup' });
  same(trace.records.filter(r => r.t === 'err').map(e => [e.event, e.error]), [['register_provider', 'rejected:queued-fixture'], ['session_start', 'rejected:direct-fixture']]);
  host.dispose();
});
for (const name of ['load-action.ts', 'load-setmodel.ts', 'load-flag.ts', 'load-throw.ts', 'load-invalid.ts', 'missing.ts']) {
  add('host-err', name, 'L1', { paths: [fixture(name)] }, async trace => {
    const host = await l1(trace, { paths: [fixture(name)] });
    same(host.loaded.extensions.length, 0); same(host.loaded.errors.length, 1);
    same(host.runtime.flagValues.has('discarded'), false); host.dispose();
  });
}
add('host-err', 'stale-context-and-actions', 'L1', {}, async trace => {
  const host = await l1(trace); const ctx = host.runner.createContext(); const cmd = host.runner.createCommandContext();
  host.dispose();
  for (const [name, action] of [['ctx.isIdle', () => ctx.isIdle()], ['ctx.ui', () => ctx.ui], ['command.waitForIdle', () => cmd.waitForIdle()], ['runner.getActiveTools', () => host.runner.getActiveTools()]]) {
    assert.throws(() => trace.call('api', { method: name }, action), /This extension ctx is stale after session replacement or reload/);
  }
});

add('host-mut', 'context-clone-chain-and-throw', 'L1', {}, async trace => {
  const original = sample('context');
  const host = await l1(trace, { plans: { a: plan('context', { mutate: { 'messages.0.content': 'mutated' } }, { throw: 'after mutation', mutate: { 'messages.0.kept': true } }), b: plan('context', { result: { messages: [{ role: 'user', content: 'replacement' }] } }), c: plan('context', { mutate: { 'messages.0.content': 'last mutation' } }) } });
  same(await dispatch(host, 'context', original), [{ role: 'user', content: 'last mutation' }]); same(original, sample('context')); trace.add('state', { original }); host.dispose();
});
for (const replacement of [null, false, 0, '', { replacement: true }]) {
  add('host-mut', `payload-replace-${JSON.stringify(replacement)}`, 'L1', { replacement }, async trace => {
    const host = await l1(trace, { plans: { a: plan('before_provider_request', { result: replacement }) } });
    same(await dispatch(host, 'before_provider_request'), replacement); host.dispose();
  });
}
add('host-mut', 'payload-mutation-survives-throw', 'L1', {}, async trace => {
  const payload = sample('before_provider_request');
  const host = await l1(trace, { plans: { a: plan('before_provider_request', { mutate: { 'payload.nested.value': 'survives' }, throw: 'mutated then threw' }), b: plan('before_provider_request', { result: undefined }) } });
  const result = await dispatch(host, 'before_provider_request', payload); same(result, { nested: { value: 'survives' }, z: 1, a: 2 }); assert.equal(result, payload); host.dispose();
});
add('host-mut', 'headers-ignore-return-retain-null', 'L1', {}, async trace => {
  const host = await l1(trace, { plans: { a: plan('before_provider_headers', { mutate: { 'headers.x-original': null }, result: { 'x-returned': 'ignored' } }) } });
  same(await dispatch(host, 'before_provider_headers'), { 'x-original': null }); host.dispose();
});
add('host-mut', 'tool-call-input-and-ignored-annotation', 'L1', {}, async trace => {
  const event = sample('tool_call');
  const host = await l1(trace, { plans: { a: plan('tool_call', { mutate: { 'input.value': 'rewritten' }, result: { annotation: 'not a veto' } }) } });
  same(await dispatch(host, 'tool_call', event), { annotation: 'not a veto' }); same(event.input.value, 'rewritten'); host.dispose();
});
add('host-mut', 'tool-result-patch-chain', 'L1', {}, async trace => {
  const host = await l1(trace, { plans: { a: plan('tool_result', { result: { content: [{ type: 'text', text: 'patched' }], ignored: true } }), b: plan('tool_result', { result: { details: { replaced: true }, isError: true } }), c: plan('tool_result', { result: { usage: { input: 2 } } }) } });
  same(await dispatch(host, 'tool_result'), { content: [{ type: 'text', text: 'patched' }], details: { replaced: true }, isError: true, usage: { input: 2 } }); host.dispose();
});
add('host-mut', 'message-end-inplace-then-replace', 'L1', {}, async trace => {
  const original = sample('message_end');
  const host = await l1(trace, { plans: { a: plan('message_end', { mutate: { 'message.content': 'inplace' } }), b: plan('message_end', { result: { message: { role: 'user', content: 'replaced' } } }), c: plan('message_end', { mutate: { 'message.content': 'final' } }) } });
  same(await dispatch(host, 'message_end', original), { role: 'user', content: 'final' }); same(original.message.content, 'inplace'); host.dispose();
});
add('host-mut', 'before-agent-start-prompt-and-messages', 'L1', {}, async trace => {
  const host = await l1(trace, { plans: { a: plan('before_agent_start', { prompt: ':a' }), b: plan('before_agent_start', { prompt: ':b' }), c: plan('before_agent_start', { prompt: ':c' }) } });
  const result = await dispatch(host, 'before_agent_start');
  same(result.systemPrompt, 'system:a:b:c'); same(result.messages.map(m => m.customType), ['a', 'b', 'c']); host.dispose();
});
add('host-mut', 'input-mutation-ignored-return-chains', 'L1', {}, async trace => {
  const host = await l1(trace, { plans: { a: plan('input', { mutate: { text: 'ignored mutation' } }), b: plan('input', { result: { action: 'transform', text: 'transformed' } }), c: plan('input', { result: { action: 'transform', text: 'last', images: [] } }) } });
  same(await dispatch(host, 'input'), { action: 'transform', text: 'last', images: [] }); host.dispose();
});
add('host-mut', 'reentrant-setModel-emits-before-return', 'L2', {}, async trace => {
  const host = await l2(trace, { paths: three, flags: {
    'oracle-a': JSON.stringify({ session_start: [{ awaitActions: true, actions: [{ method: 'setModel', args: [modelDefinition('nested')] }] }] }),
    'oracle-b': JSON.stringify({ model_select: [{ actions: [{ method: 'setActiveTools', args: [[]] }] }] }),
  }, script: [] });
  await host.session.waitForIdle(); host.state('nested model'); same(host.session.model.id, 'nested');
  const modelSelected = trace.records.findIndex(r => r.t === 'event' && r.event === 'model_select' && r.phase === 'return');
  const startReturned = trace.records.findIndex(r => r.t === 'handler' && r.event === 'session_start' && r.order === 1 && r.phase === 'return');
  assert.ok(modelSelected >= 0 && startReturned > modelSelected);
  same(host.session.getActiveToolNames(), []); host.dispose();
});

for (const [id, options, expected] of [
  ['default-extension-tools', {}, ['echo', 'other']],
  ['explicit-allow-list', { tools: ['echo'] }, ['echo']],
  ['no-tools-builtins-only', { noTools: true }, ['echo', 'other']],
  ['no-tools-all', { noTools: 'all' }, []],
  ['excluded-tool', { excludeTools: ['echo'] }, ['other']],
]) {
  add('host-tools', id, 'L2', options, async trace => { const host = await l2(trace, { ...options, script: [] }); host.state(id); same(host.session.getActiveToolNames(), expected); host.dispose(); });
}
add('host-tools', 'set-active-order-duplicates-unknown', 'L2', {}, async trace => {
  const host = await l2(trace, { script: [] }); await host.session.prompt('/tools other,echo,missing,echo'); host.state('replaced'); same(host.session.getActiveToolNames(), ['other', 'echo', 'echo']); host.dispose();
});
add('host-tools', 'same-extension-replacement-and-builtin-override', 'L2', {}, async trace => {
  const host = await l2(trace, { paths: [fixture('session.ts'), fixture('read-override.ts')], script: [{ calls: [{ name: 'read' }] }, { text: 'done' }] });
  same(trace.records.filter(r => r.t === 'api' && r.method === 'pi.registerTool' && r.phase === 'call' && r.args[0].name === 'echo').length, 2);
  same(host.session.getAllTools().find(t => t.name === 'echo').description, 'Echo a value');
  same(host.session.getAllTools().find(t => t.name === 'read').description, 'Override builtin read');
  await host.session.prompt('use read'); host.assertConsumed(); host.state('override'); host.dispose();
});
add('host-tools', 'active-changes-during-tool-next-request', 'L2', {}, async trace => {
  const host = await l2(trace, { script: [{ calls: [{ name: 'echo', args: { value: 'activate', mode: 'activate' } }] }, { text: 'done' }] });
  await host.session.prompt('activate'); host.assertConsumed(); host.state('active during tool');
  const requests = trace.records.filter(r => r.t === 'req' && r.phase === 'context');
  same(requests.map(r => r.context.tools.map(t => t.name)), [['echo', 'other'], ['other', 'echo', 'echo']]); host.dispose();
});
add('host-tools', 'duplicate-across-extensions-diagnostics', 'L2', {}, async trace => {
  const host = await l2(trace, { paths: [fixture('session.ts'), fixture('conflict.ts')], script: [] });
  same(host.extensionsResult.errors.length, 2); host.state('conflicts'); host.dispose();
});
add('host-tools', 'reload-and-model-switch', 'L2', {}, async trace => {
  const host = await l2(trace, { script: [] });
  await host.session.prompt('/tools echo'); await host.session.setModel(modelDefinition('next'));
  same(host.session.getActiveToolNames(), ['echo']);
  await host.session.reload({ beforeSessionStart: host.attach }); host.state('reloaded');
  same(host.session.getActiveToolNames(), ['echo', 'other']); host.dispose();
});

for (const mode of ['mutate', 'veto', 'throw', 'throw-string', 'execute-throw', 'returned-isError']) {
  add('host-sess', `tool-${mode}`, 'L2', { mode }, async trace => {
    const host = await l2(trace, { script: [{ calls: [{ name: 'echo', args: { value: 'original', mode } }] }, { text: 'done' }] });
    await host.session.prompt('use echo'); host.assertConsumed(); host.state(mode);
    const result = host.session.messages.find(m => m.role === 'toolResult');
    same(result.isError, ['veto', 'throw', 'throw-string', 'execute-throw'].includes(mode));
    same(result.content[0].text, { mutate: 'mutated after validation', veto: 'fixture veto', throw: 'tool call exploded', 'throw-string': 'Extension failed, blocking execution: string tool call', 'execute-throw': 'execute exploded', 'returned-isError': 'original' }[mode]); host.dispose();
  });
}
for (const behavior of ['timing', 'custom-held', 'user-followup', 'user-stream-error', 'user-end-error', 'payload-rewrite', 'payload-throw', 'result-patch']) {
  const script = behavior === 'user-followup' ? [{ text: 'first' }, { text: 'second' }] : behavior === 'result-patch' ? [{ calls: [{ name: 'echo', args: { value: 'original' } }] }, { text: 'done' }] : [{ text: 'answer' }];
  add('host-sess', behavior, 'L2', { behavior, script }, async trace => {
    const host = await l2(trace, { flags: { 'oracle-behavior': behavior }, script });
    await host.session.prompt('hello'); host.assertConsumed(); host.state(behavior);
    const entries = host.manager.getEntries();
    if (behavior === 'timing') {
      const types = entries.filter(e => e.type === 'message' || e.type === 'custom').map(e => e.type === 'message' ? e.message.role : e.customType);
      same(types, ['user', 'during_start', 'during_update', 'before_assistant_entry', 'assistant', 'turn_end', 'agent_end', 'agent_settled']);
    }
    if (behavior.endsWith('-error')) same(trace.records.filter(r => r.t === 'err').map(r => r.event), ['send_user_message']);
    if (behavior.startsWith('user-')) {
      const call = trace.records.findIndex(r => r.t === 'api' && r.method === 'pi.sendUserMessage' && r.phase === 'call');
      const returned = trace.records.findIndex((r, i) => i > call && r.t === 'api' && r.method === 'pi.sendUserMessage' && r.phase === 'return');
      assert.ok(trace.records.slice(call, returned).some(r => r.t === 'handler' && r.event === 'input' && r.phase === 'call'), 'input runs BEFORE sendUserMessage returns');
    }
    if (behavior === 'payload-throw') {
      const request = trace.records.find(r => r.t === 'req' && r.phase === 'after_before_provider_request');
      same(request.payload.survivesThrow, true);
    }
    host.dispose();
  });
}
add('host-sess', 'idle-custom-nextTurn-and-user', 'L2', {}, async trace => {
  const host = await l2(trace, { script: [{ text: 'response' }] });
  await host.session.prompt('/custom idle append'); await host.session.prompt('/next next turn'); host.state('queued nextTurn');
  const settled = new Promise(resolve => { const off = host.session.subscribe(e => { if (e.type === 'agent_settled') { off(); resolve(); } }); });
  await host.session.prompt('/user /probe literal not command'); await settled;
  host.assertConsumed(); host.state('extension user done');
  same(host.session.messages.map(m => m.role), ['custom', 'user', 'custom', 'assistant']); host.dispose();
});

for (const args of ['one  two "quoted"', '', '  leading']) {
  add('host-cmd', `args-${JSON.stringify(args)}`, 'L2', { text: `/probe ${args}` }, async trace => {
    const host = await l2(trace, { script: [] }); await host.session.prompt(`/probe ${args}`); host.state('command only');
    same(host.session.messages, []); same(calls(trace, 'input').length, 0); same(calls(trace, 'agent_settled').length, 0);
    const command = host.session.extensionRunner.getRegisteredCommands().find(c => c.name === 'probe');
    trace.add('state', { completions: command.getArgumentCompletions('pre') }); host.dispose();
  });
}
add('host-cmd', 'command-error-reported-not-rejected', 'L2', {}, async trace => {
  const host = await l2(trace, { script: [] }); await host.session.prompt('/boom');
  const errors = trace.records.filter(r => r.t === 'err'); same(errors.map(e => [e.extensionPath, e.event, e.error]), [['command:boom', 'command', 'command exploded']]); host.dispose();
});
add('host-cmd', 'duplicate-command-invocations', 'L2', {}, async trace => {
  const host = await l2(trace, { paths: [fixture('session.ts'), fixture('conflict.ts')], script: [] });
  const commands = host.session.extensionRunner.getRegisteredCommands(); trace.add('state', { commands });
  const probes = commands.filter(c => c.name === 'probe'); same(probes.map(c => c.invocationName), ['probe:1', 'probe:2']);
  await host.session.prompt('/probe:1 first'); await host.session.prompt('/probe:2 second'); host.dispose();
});

for (const mode of ['print', 'json', 'rpc', 'tui']) {
  add('host-ui', `ui-${mode}`, 'L1', { mode }, async trace => {
    const host = await l1(trace, { mode, ui: mode === 'rpc' || mode === 'tui' });
    const ctx = host.runner.createContext(); trace.add('state', { mode: ctx.mode, hasUI: ctx.hasUI });
    for (const [method, args] of [['select', ['choose', ['a', 'b']]], ['confirm', ['confirm', 'sure?']], ['input', ['input', 'placeholder']], ['editor', ['editor', 'prefill']], ['custom', [() => {}]]]) {
      const result = await ctx.ui[method](...args); trace.add('state', { method, result }); same(result, method === 'confirm' ? false : undefined);
    }
    ctx.ui.notify('message', 'warning'); ctx.ui.setStatus('key', 'status'); ctx.ui.setWidget('widget', ['one', 'two']);
    // Await the already-scheduled microtasks by emitting an explicit finite barrier.
    await Promise.resolve(); host.dispose();
  });
}

for (const mode of ['tui', 'rpc']) {
  const uiAnswers = { select: 'b', confirm: true, input: 'typed', editor: 'edited', custom: 'custom answer' };
  add('host-ui', `scripted-answers-${mode}`, 'L1', { mode, uiAnswers }, async trace => {
    const host = await l1(trace, { mode, ui: true, uiAnswers });
    const ctx = host.runner.createContext();
    same(ctx.hasUI, true);
    for (const [method, args] of [['select', ['choose', ['a', 'b']]], ['confirm', ['confirm', 'sure?']], ['input', ['input']], ['editor', ['editor']], ['custom', [() => {}]]]) {
      same(await ctx.ui[method](...args), uiAnswers[method]);
    }
    const off = ctx.ui.onTerminalInput(() => {}); off();
    await Promise.resolve(); host.dispose();
  });
}

add('host-bus', 'order-unsubscribe-and-dispose', 'L2', {}, async trace => {
  const host = await l2(trace, { paths: [fixture('bus.ts')], script: [] });
  await host.session.prompt('/bus');
  same(host.manager.getEntries().filter(e => e.type === 'custom').map(e => e.customType), ['bus-first', 'bus-second', 'bus-second']);
  host.state('bus'); host.dispose();
  const before = host.manager.getEntries().length;
  host.bus.emit('oracle', { n: 3 }); await Promise.resolve();
  same(host.manager.getEntries().length, before); // Invalidation removed even the still-subscribed second listener.
  trace.add('state', { operation: 'bus_after_dispose', entries: before });
});

add('host-life', 'new-session-factories-stale-context', 'L2 + runtimeHost', {}, async trace => {
  const { AgentSessionRuntime } = await pi('core/agent-session-runtime.js');
  const initial = await l2(trace, { script: [] });
  const services = { cwd, agentDir };
  let generation = 1;
  let current = initial;
  const runtime = new AgentSessionRuntime(initial.session, services, async options => {
    trace.add('state', { operation: 'create_runtime', generation: ++generation, event: options.sessionStartEvent });
    current = await l2(trace, { manager: options.sessionManager, sessionStartEvent: options.sessionStartEvent, script: [], bind: false });
    return { ...current, services, diagnostics: [] };
  });
  runtime.setRebindSession(async () => {
    trace.add('state', { operation: 'rebind_session' });
    await runtime.session.bindExtensions(current.bindings);
  });
  const stale = initial.session.extensionRunner.createContext();
  same(await runtime.newSession({ withSession: async fresh => { same(fresh.isIdle(), true); fresh.ui.notify('fresh', 'info'); } }), { cancelled: false });
  assert.throws(() => trace.call('api', { method: 'oldCtx.isIdle' }, () => stale.isIdle()), /This extension ctx is stale/);
  same(generation, 2); await runtime.dispose();
});
add('host-life', 'switch-veto-keeps-runtime', 'L2 + runtimeHost', {}, async trace => {
  const { AgentSessionRuntime } = await pi('core/agent-session-runtime.js');
  const host = await l2(trace, { flags: { 'oracle-behavior': 'cancel-switch' }, script: [] });
  const runtime = new AgentSessionRuntime(host.session, { cwd, agentDir }, async () => { throw new Error('must not recreate'); });
  same(await runtime.newSession(), { cancelled: true }); same(host.session.isIdle, true); await runtime.dispose();
});
add('host-life', 'print-mode-awaits-shutdown', 'L2 + print-mode', {}, async trace => {
  const { AgentSessionRuntime } = await pi('core/agent-session-runtime.js');
  const { runPrintMode } = await pi('modes/print-mode.js');
  const host = await l2(trace, { script: [] });
  const runtime = new AgentSessionRuntime(host.session, { cwd, agentDir }, async () => { throw new Error('not replacing'); });
  same(await runPrintMode(runtime, { mode: 'text', messages: ['/probe before exit'] }), 0);
  trace.add('state', { operation: 'runPrintMode_returned' });
  assert.ok(trace.records.findIndex(r => r.t === 'handler' && r.event === 'session_shutdown' && r.phase === 'return') < trace.records.length - 1);
});

add('host-tools', 'dynamic-registration-activation', 'L2', {}, async trace => {
  const host = await l2(trace, { script: [{ calls: [{ name: 'dynamic' }] }, { text: 'done' }] });
  await host.session.prompt('/tools echo');
  await host.session.prompt('/register dynamic');
  same(host.session.getActiveToolNames(), ['echo', 'dynamic']);
  await host.session.prompt('/tools echo');
  await host.session.prompt('/register dynamic'); // Replacement does not re-enable an inactive known name.
  same(host.session.getActiveToolNames(), ['echo']);
  await host.session.prompt('/tools dynamic'); await host.session.prompt('dynamic tool');
  host.assertConsumed(); host.state('dynamic registration'); host.dispose();
});
add('host-cmd', 'command-during-paused-response', 'L2', { script: [{ text: 'answer', pause: 'response' }] }, async trace => {
  const host = await l2(trace, { script: [{ text: 'answer', pause: 'response' }] });
  const prompt = host.session.prompt('run');
  await host.reached('response');
  same(host.session.isStreaming, true);
  await host.session.prompt('/probe during stream');
  same(calls(trace, 'input').length, 1); // The command did not pass through input.
  const entry = host.manager.getEntries().find(e => e.type === 'custom' && e.customType === 'command');
  same(entry.data, { args: 'during stream', idle: false });
  host.resume('response'); await prompt; host.assertConsumed(); host.dispose();
});
add('host-sess', 'sendMessage-trigger-starts-inline', 'L2', {}, async trace => {
  const host = await l2(trace, { script: [{ text: 'answer' }] });
  const settled = new Promise(resolve => { const off = host.session.subscribe(e => { if (e.type === 'agent_settled') { off(); resolve(); } }); });
  await host.session.prompt('/trigger run from custom'); await settled;
  host.assertConsumed();
  const begin = trace.records.findIndex(r => r.t === 'api' && r.method === 'pi.sendMessage' && r.phase === 'call');
  const end = trace.records.findIndex((r, i) => i > begin && r.t === 'api' && r.method === 'pi.sendMessage' && r.phase === 'return');
  assert.ok(trace.records.slice(begin, end).some(r => r.t === 'event' && r.event === 'agent_start' && r.phase === 'call'));
  host.state('custom triggered'); host.dispose();
});
add('host-sess', 'fresh-session-deferred-disk-write', 'L2 + persisted SessionManager', {}, async trace => {
  const { SessionManager } = await pi('core/session-manager.js');
  const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'deferred'));
  const host = await l2(trace, { manager, script: [{ text: 'answer' }] });
  await host.session.prompt('/custom before first assistant');
  const file = manager.getSessionFile();
  trace.add('fs', { operation: 'exists', file, result: existsSync(file) }); same(existsSync(file), false);
  await host.session.prompt('flush'); host.assertConsumed();
  const entries = readFileSync(file, 'utf8').trim().split('\n').map(line => JSON.parse(line));
  trace.add('fs', { operation: 'readSession', file, entries });
  same(entries.map(e => e.type), ['session', 'model_change', 'thinking_level_change', 'custom_message', 'message', 'message']);
  host.dispose();
});
add('host-life', 'resume-session-through-runtimeHost', 'L2 + runtimeHost', {}, async trace => {
  const { SessionManager } = await pi('core/session-manager.js');
  const { AgentSessionRuntime } = await pi('core/agent-session-runtime.js');
  const target = SessionManager.create(cwd, join(sandbox, 'sessions', 'resume'));
  const saved = await l2(trace, { manager: target, script: [{ text: 'saved response' }] });
  await saved.session.prompt('saved prompt'); saved.dispose();
  let current = await l2(trace, { script: [] });
  const initial = current;
  const services = { cwd, agentDir };
  const runtime = new AgentSessionRuntime(current.session, services, async options => {
    current = await l2(trace, { manager: options.sessionManager, sessionStartEvent: options.sessionStartEvent, script: [], bind: false });
    return { ...current, services, diagnostics: [] };
  });
  runtime.setRebindSession(async () => { await current.session.bindExtensions(current.bindings); });
  const captured = initial.session.extensionRunner.createCommandContext();
  same(await runtime.switchSession(target.getSessionFile(), { withSession: async ctx => same(ctx.sessionManager.getBranch().filter(e => e.type === 'message').length, 2) }), { cancelled: false });
  assert.throws(() => trace.call('api', { method: 'oldCommandCtx.cwd' }, () => captured.cwd), /This extension ctx is stale/);
  current.state('resumed'); await runtime.dispose();
});

// Comparator controls mutate a measured semantic fact, then use the SAME byte comparator as --check.
export function negativeControl(group, cases, compare) {
  const changed = structuredClone(cases);
  let target, deviation;
  const choose = id => { target = changed.find(c => c.id === id); assert.ok(target, `negative control missing ${id}`); return target.trace; };
  switch (group) {
    case 'host-order': {
      const trace = choose('ordered-session_start'); deviation = 'attribute first handler to the wrong extension';
      trace.find(r => r.t === 'handler' && r.phase === 'call').ext = '$WORKTREE/tools/ext_oracle/fixtures/order-c.ts'; break;
    }
    case 'host-err': {
      const trace = choose('reported-texts-print'); deviation = 'wrong print error prefix';
      const error = trace.find(r => r.t === 'err' && r.source === 'mode');
      error.text = error.text.replace('Extension error', 'Extension failed'); break;
    }
    case 'host-mut': {
      const trace = choose('payload-mutation-survives-throw'); deviation = 'roll back in-place mutation on throw';
      trace.find(r => r.t === 'event' && r.phase === 'return').result.nested.value = 'original'; break;
    }
    case 'host-tools': {
      const trace = choose('set-active-order-duplicates-unknown'); deviation = 'sort and deduplicate active tools';
      trace.find(r => r.t === 'state' && r.label === 'replaced').activeTools = ['echo', 'other']; break;
    }
    case 'host-sess': {
      const trace = choose('fresh-session-deferred-disk-write'); deviation = 'persist before first assistant';
      trace.find(r => r.t === 'fs' && r.operation === 'exists').result = true; break;
    }
    case 'host-cmd': {
      const trace = choose('args-"one  two \\"quoted\\""'); deviation = 'tokenize command arguments';
      trace.find(r => r.t === 'handler' && r.event === 'command' && r.phase === 'call').args = 'one two quoted'; break;
    }
    case 'host-ui': {
      const trace = choose('ui-print'); deviation = 'pretend print has a UI';
      trace.find(r => r.t === 'state' && Object.hasOwn(r, 'hasUI')).hasUI = true; break;
    }
    case 'host-bus': {
      const trace = choose('order-unsubscribe-and-dispose'); deviation = 'run unsubscribed first listener again';
      trace.filter(r => r.t === 'entry' && r.entry.type === 'custom').at(-1).entry.customType = 'bus-first'; break;
    }
    case 'host-life': {
      const trace = choose('print-mode-awaits-shutdown'); deviation = 'return from print before shutdown settles';
      const shutdown = trace.findIndex(r => r.t === 'handler' && r.event === 'session_shutdown' && r.phase === 'return');
      const exit = trace.findIndex(r => r.t === 'state' && r.operation === 'runPrintMode_returned');
      assert.ok(shutdown >= 0 && exit > shutdown);
      [trace[shutdown], trace[exit]] = [trace[exit], trace[shutdown]];
      trace.forEach((r, i) => { r.i = i; }); break;
    }
    default: return x3.negativeControl(group, cases, compare);
  }
  assert.throws(() => compare(JSON.stringify(changed), JSON.stringify(cases), `negative-control:${group}`), /byte mismatch/);
  return { kind: 'comparator-mutation', case: target.id, deviation, rejected: true };
}

// X3-oracle: the new groups live in their own module and are registered from the end of this file,
// after every line number an existing reference trace records (scenarios.mjs:92; lib.mjs:139,193,273),
// so adding them cannot shift a recorded stack line. `x3` is bound during module evaluation;
// negativeControl only reads it once the harness calls it.
const x3 = await import('./scenarios-x3.mjs');
x3.register(add);
