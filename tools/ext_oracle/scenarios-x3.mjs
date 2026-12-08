// X3-oracle: the actual-Pi reference rows the X3 Zig work (run events and loop sites) replays.
//
// This module only *drives* real Pi through lib.mjs's L2 constructor (real createAgentSession,
// real agent loop, real SessionManager, scripted provider transport). Every recorded value comes
// from Pi; cases assert Pi's measured behavior and never author an expected trace.
//
// Groups:
//   host-retry  EH21 (+ the retry/continuation half of EH19)
//   host-loop   EH18 (context) and EH19 (before_agent_start / input / command bypass)
//   host-queue  EH22 (appendEntry / sendMessage / sendUserMessage matrix)
//   host-replay EH23 (details round trip, custom_message customType on disk resume)
//
// Backoff: the harness mocks setTimeout; a retry case awaits Pi's own `auto_retry_start` event and
// then advances the mocked clock in two explicit steps (delayMs - 1, then 1). Pi's real backoff
// arithmetic (baseDelayMs * 2 ** (n-1)) is recorded; nothing is waited for.
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { mock } from 'node:test';
import { l2, three, fixture, pi, cwd, sandbox, same, Trace } from './lib.mjs';

const probe = fixture('probe.ts');
// Pi embeds the clock in a disk session's filename; re-pin it so explicit backoff ticks in an
// earlier case/group can never change a recorded name. Traces never carry timestamps.
const clock = Date.UTC(2026, 0, 2, 3, 4, 5);
const pinClock = () => mock.timers.setTime(clock);
const behavior = points => JSON.stringify({ points });
const handlerCall = (trace, event) => trace.records.filter(r => r.t === 'handler' && r.phase === 'call' && r.event === event);
const events = (trace, type) => trace.records.filter(r => r.t === 'msg' && r.event.type === type).map(r => r.event);
const requests = (trace, phase) => trace.records.filter(r => r.t === 'req' && r.phase === phase);
const entryShape = entries => entries.map(entry => (entry.type === 'custom' || entry.type === 'custom_message' ? `${entry.type}:${entry.customType}` : entry.type));
const errors = trace => trace.records.filter(r => r.t === 'err');
// Finding-5 guard: every wait must have a failure path. Race the expected event against the run
// completing; if Pi finishes without it, fail with a named error instead of hanging forever.
function beforeCompletion(trace, label, wait, done) {
  const missing = done.then(
    () => { throw new Error(`${label} was never reached in ${trace.name}: the prompt completed first`); },
    error => { throw new Error(`${label} was never reached in ${trace.name}: prompt rejected (${error.message})`); });
  return Promise.race([wait, missing]);
}
// Finding-1 record: the live queue and persistence facts AT an open response, recorded rather than
// only asserted, so a port that routes a steer into the follow-up queue (or persists early) cannot
// reproduce the trace.
function openResponse(trace, host, point) {
  const queue = q => ({ count: q.messages.length, customTypes: q.messages.map(m => m.customType ?? m.role ?? null) });
  const state = { operation: 'open_response', point, isStreaming: host.session.isStreaming, isRetrying: host.session.isRetrying,
    steering: queue(host.session.agent.steeringQueue), followUp: queue(host.session.agent.followUpQueue),
    hasQueuedMessages: host.session.agent.hasQueuedMessages(), pendingMessageCount: host.session.pendingMessageCount,
    customMessageEntries: host.manager.getEntries().filter(e => e.type === 'custom_message').length,
    customMessagesInState: host.session.messages.filter(m => m.customType !== undefined).length, rolesInState: host.session.messages.map(m => m.role) };
  trace.add('state', state);
  return state;
}
// A retry is only ever advanced here: await Pi's own auto_retry_start, then advance the mocked clock
// in two explicit steps; the recorded facts are Pi's emitted delayMs and the session flags read at
// those two points (no claim is made about the registered timer itself).
async function retryTick(trace, host, watches, prompt) {
  const event = await beforeCompletion(trace, 'auto_retry_start', watches.next(), prompt);
  trace.add('state', { operation: 'retry_pending', attempt: event.attempt, maxAttempts: event.maxAttempts, delayMs: event.delayMs,
    errorMessage: event.errorMessage, isRetrying: host.session.isRetrying, retryAttempt: host.session.retryAttempt,
    isIdle: host.session.isIdle, isStreaming: host.session.isStreaming });
  same(host.session.isRetrying, true);
  // Observation only: the recorded facts are Pi's emitted delayMs and the session flags read just
  // before and just after the two advances. mock.timers exposes no timer listing, so nothing is
  // claimed about the registered timer beyond the delayMs Pi itself emitted.
  mock.timers.tick(event.delayMs - 1);
  await Promise.resolve(); // one microtask turn: the still-pending sleep must not have resumed
  trace.add('state', { operation: 'retry_backoff_short', advancedMs: event.delayMs - 1, isRetrying: host.session.isRetrying, retryAttempt: host.session.retryAttempt });
  same(host.session.isRetrying, true);
  same(host.session.retryAttempt, event.attempt);
  mock.timers.tick(1);
  await Promise.resolve();
  trace.add('state', { operation: 'retry_backoff_elapsed', advancedMs: 1, isRetrying: host.session.isRetrying, retryAttempt: host.session.retryAttempt });
  same(host.session.isRetrying, false);
}
// Pi's own deserialization result, recorded entry by entry so the port can diff its reopened
// session against it (ids keep the ordinals the live session already used).
function recordReopened(trace, reopened) {
  trace.trackId(reopened.getSessionId());
  for (const entry of reopened.getEntries()) {
    trace.trackId(entry.id);
    trace.add('entry', { operation: 'reopen', entry });
  }
  return reopened;
}
function sessionLines(file) {
  return readFileSync(file, 'utf8').trim().split('\n').map(line => JSON.parse(line));
}

export function register(add) {
  // ------------------------------------------------------------------ host-retry (EH21)
  add('host-retry', 'retry-then-success', 'L2', { retry: { enabled: true, maxRetries: 2, baseDelayMs: 2000 } }, async trace => {
    const host = await l2(trace, { paths: [probe], retry: { enabled: true, maxRetries: 2, baseDelayMs: 2000 },
      flags: { 'oracle-probe': behavior({ before_agent_start: { message: { customType: 'retry-note', content: 'attempt note', display: false, details: { from: 'before_agent_start' } } },
        before_provider_headers: { times: 2, mutate: { 'headers.x-probe': 'every-attempt' } } }) },
      script: [{ error: 'overloaded_error: provider is overloaded', usage: { input: 3, output: 0, totalTokens: 3 } }, { text: 'recovered', usage: { input: 5, output: 2, totalTokens: 7 } }] });
    const watches = host.watch('auto_retry_start');
    const prompt = host.session.prompt('hello');
    await retryTick(trace, host, watches, prompt);
    await prompt;
    pinClock();
    host.assertConsumed();
    // agent_end(willRetry) then agent_start around the retry; turnIndex resets on the second run.
    same(events(trace, 'agent_start').length, 2);
    same(events(trace, 'agent_end').map(event => event.willRetry), [true, false]);
    same(trace.records.filter(r => r.t === 'handler' && r.event === 'turn_start' && r.phase === 'call').map(r => r.before.turnIndex), [0, 0]);
    same(trace.records.filter(r => r.t === 'handler' && r.event === 'turn_end' && r.phase === 'call').map(r => r.before.turnIndex), [0, 0]);
    same(events(trace, 'agent_settled').length, 1);
    // before_agent_start runs once per prompt: not refired for the retried run.
    same(handlerCall(trace, 'before_agent_start').length, 1);
    same(events(trace, 'auto_retry_start').map(event => [event.attempt, event.maxAttempts, event.delayMs]), [[1, 2, 2000]]);
    same(events(trace, 'auto_retry_end').map(event => [event.success, event.attempt]), [[true, 1]]);
    // Provider hooks fire once per attempt (two requests), and the header hook result is per attempt.
    same(requests(trace, 'context').length, 2);
    same(requests(trace, 'before_provider_request').map(r => r.headers['x-probe']), ['every-attempt', 'every-attempt']);
    same(handlerCall(trace, 'before_provider_request').length, 2);
    same(handlerCall(trace, 'after_provider_response').length, 2);
    // The failed assistant response is persisted but removed from agent state for the retry.
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'custom_message:retry-note', 'message', 'message']);
    same(host.manager.getEntries().filter(e => e.type === 'message').map(e => [e.message.role, e.message.stopReason ?? null]), [['user', null], ['assistant', 'error'], ['assistant', 'stop']]);
    same(host.session.messages.map(m => [m.role, m.customType ?? null]), [['user', null], ['custom', 'retry-note'], ['assistant', null]]);
    host.state('after retry');
    host.dispose();
  });
  add('host-retry', 'retry-exhausted-final-failure', 'L2', { retry: { enabled: true, maxRetries: 2, baseDelayMs: 2000 } }, async trace => {
    const host = await l2(trace, { paths: [probe], retry: { enabled: true, maxRetries: 2, baseDelayMs: 2000 },
      script: [{ error: 'rate limit exceeded' }, { error: 'rate limit exceeded again' }, { error: 'rate limit exceeded for good' }] });
    const watches = host.watch('auto_retry_start');
    const prompt = host.session.prompt('hello');
    await retryTick(trace, host, watches, prompt);
    await retryTick(trace, host, watches, prompt);
    await prompt;
    pinClock();
    host.assertConsumed();
    same(events(trace, 'auto_retry_start').map(event => [event.attempt, event.delayMs]), [[1, 2000], [2, 4000]]);
    same(events(trace, 'auto_retry_end').map(event => [event.success, event.attempt, event.finalError]), [[false, 2, 'rate limit exceeded for good']]);
    same(events(trace, 'agent_start').length, 3);
    same(events(trace, 'agent_end').map(event => event.willRetry), [true, true, false]);
    same(events(trace, 'agent_settled').length, 1);
    same(requests(trace, 'context').length, 3);
    const messages = host.manager.getEntries().filter(e => e.type === 'message');
    same(messages.map(e => [e.message.role, e.message.stopReason ?? null]), [['user', null], ['assistant', 'error'], ['assistant', 'error'], ['assistant', 'error']]);
    same(host.session.messages.map(m => [m.role, m.stopReason ?? null]), [['user', null], ['assistant', 'error']]);
    host.state('exhausted');
    host.dispose();
  });
  for (const [id, message] of [['non-retryable-quota', 'insufficient_quota: billing hard limit reached'], ['non-retryable-plain', 'invalid request: unknown tool name']]) {
    add('host-retry', id, 'L2', { retry: { enabled: true, maxRetries: 3, baseDelayMs: 2000 }, message }, async trace => {
      const host = await l2(trace, { paths: [probe], retry: { enabled: true, maxRetries: 3, baseDelayMs: 2000 }, script: [{ error: message }] });
      // Fail immediately (in Pi's own listener) if this error were classified as retryable: sitting in
      // mocked backoff would otherwise stall the case until the real-time watchdog fires.
      let unexpectedRetry = 0;
      const off = host.session.subscribe(event => {
        if (event.type === 'auto_retry_start') { unexpectedRetry++; throw new Error(`unexpected auto_retry_start (attempt ${event.attempt}) for a non-retryable error in ${trace.name}`); }
      });
      await host.session.prompt('hello');
      off();
      same(unexpectedRetry, 0);
      host.assertConsumed();
      same(events(trace, 'auto_retry_start').length, 0);
      same(events(trace, 'auto_retry_end').length, 0);
      same(events(trace, 'agent_start').length, 1);
      same(events(trace, 'agent_end').map(event => event.willRetry), [false]);
      same(events(trace, 'agent_settled').length, 1);
      same(requests(trace, 'context').length, 1);
      same(host.manager.getEntries().filter(e => e.type === 'message').map(e => [e.message.role, e.message.stopReason ?? null, e.message.errorMessage ?? null]),
        [['user', null, null], ['assistant', 'error', message]]);
      host.state('non-retryable');
      host.dispose();
    });
  }
  add('host-retry', 'continuation-does-not-refire-before-agent-start', 'L2', { retry: { enabled: true, maxRetries: 1, baseDelayMs: 2000 } }, async trace => {
    const host = await l2(trace, { paths: [probe], retry: { enabled: true, maxRetries: 1, baseDelayMs: 2000 },
      flags: { 'oracle-probe': behavior({ before_agent_start: { message: { customType: 'start-note', content: 'start', display: false } },
        agent_end: { sendMessage: { customType: 'queued-followup', content: 'continue from agent_end', display: false }, sendOptions: { deliverAs: 'followUp' } } }) },
      script: [{ text: 'first' }, { text: 'second' }] });
    await host.session.prompt('hello');
    host.assertConsumed();
    same(events(trace, 'agent_start').length, 2);
    same(events(trace, 'agent_end').length, 2);
    same(events(trace, 'agent_settled').length, 1);
    same(handlerCall(trace, 'before_agent_start').length, 1);
    same(events(trace, 'auto_retry_start').length, 0);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'custom_message:start-note', 'message', 'custom_message:queued-followup', 'message']);
    same(host.manager.getEntries().filter(e => e.type === 'custom_message').map(e => e.customType), ['start-note', 'queued-followup']);
    host.state('continuation');
    host.dispose();
  });

  // ------------------------------------------------------------------ host-loop (EH18, EH19)
  add('host-loop', 'context-clone-isolation', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ context: { mutate: { 'messages.0.content.0.text': 'mutated inside context' } } }) },
      script: [{ text: 'answer' }] });
    await host.session.prompt('hello');
    host.assertConsumed();
    // The handler sees a deep clone: its in-place mutation reaches the request but not agent state.
    same(host.session.messages[0].content[0].text, 'hello');
    same(requests(trace, 'context')[0].context.messages[0].content[0].text, 'mutated inside context');
    same(host.manager.getEntries().filter(e => e.type === 'message').map(e => e.message.role), ['user', 'assistant']);
    same(host.manager.getEntries().find(e => e.type === 'message').message.content[0].text, 'hello');
    trace.add('state', { operation: 'clone_isolation', sessionText: host.session.messages[0].content[0].text, requestText: requests(trace, 'context')[0].context.messages[0].content[0].text });
    host.state('isolated');
    host.dispose();
  });
  add('host-loop', 'context-identity-round-trip-usage-grouping', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe], tools: ['probe-echo'],
      flags: { 'oracle-probe': behavior({ context: { returnMessages: true, times: 2 } }) },
      script: [{ calls: [{ name: 'probe-echo', args: { value: 'v1' } }], usage: { input: 11, output: 4, totalTokens: 15, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } } },
        { text: 'done', usage: { input: 21, output: 6, totalTokens: 27, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } } }] });
    await host.session.prompt('use probe-echo');
    host.assertConsumed();
    const requests_ = requests(trace, 'context');
    same(requests_.length, 2);
    // Second request keeps Pi's grouping and the assistant usage the round trip passed through.
    same(requests_[1].context.messages.map(m => m.role), ['user', 'assistant', 'toolResult']);
    same(requests_[1].context.messages[1].content.map(c => c.type), ['toolCall']);
    same(requests_[1].context.messages[1].usage.totalTokens, 15);
    same(requests_[1].context.messages[1].usage.input, 11);
    same(requests_[1].context.messages[2].toolCallId, requests_[1].context.messages[1].content[0].id);
    same(requests_[1].context.messages[2].content[0].text, 'v1');
    same(host.manager.getEntries().filter(e => e.type === 'message').map(e => e.message.role), ['user', 'assistant', 'toolResult', 'assistant']);
    same(host.manager.getEntries().filter(e => e.type === 'message')[3].message.usage.totalTokens, 27);
    host.state('grouped');
    host.dispose();
  });
  add('host-loop', 'context-custom-type-visible-to-handler-only', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ before_agent_start: { message: { customType: 'ctx-note', content: 'note body', display: false, details: { d: 1 } } } }) },
      script: [{ text: 'answer' }] });
    await host.session.prompt('hello');
    host.assertConsumed();
    // Extensions see role custom + customType; the converted request/payload see a user message.
    const seen = handlerCall(trace, 'context')[0].before.messages;
    same(seen.map(m => [m.role, m.customType ?? null]), [['user', null], ['custom', 'ctx-note']]);
    same(seen[1].details, { d: 1 });
    same(requests(trace, 'context')[0].context.messages.map(m => m.role), ['user', 'user']);
    const payload = requests(trace, 'before_provider_request')[0].payload;
    same(payload.messages.map(m => m.role), ['user', 'user']);
    same(payload.messages[1].content, [{ type: 'text', text: 'note body' }]);
    same(Object.hasOwn(payload.messages[1], 'customType'), false);
    same(Object.hasOwn(payload.messages[1], 'details'), false);
    host.state('custom type');
    host.dispose();
  });
  add('host-loop', 'context-chain-order-across-extensions', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: three, flags: {
      'oracle-a': JSON.stringify({ context: [{ mutate: { 'messages.0.content.0.text': 'first' } }, {}] }),
      'oracle-b': JSON.stringify({ context: [{ result: { messages: [{ role: 'user', content: [{ type: 'text', text: 'replacement from b' }] }] } }, {}] }),
      'oracle-c': JSON.stringify({ context: [{ mutate: { 'messages.0.content.0.text': 'third-sees-replacement' } }, {}] }),
    }, script: [{ text: 'answer' }] });
    await host.session.prompt('hello');
    host.assertConsumed();
    same(trace.records.filter(r => r.t === 'handler' && r.event === 'context' && r.phase === 'call').map(r => [r.ext.split('/').at(-1), r.order]), [['order-a.ts', 1], ['order-a.ts', 2], ['order-b.ts', 1], ['order-b.ts', 2], ['order-c.ts', 1], ['order-c.ts', 2]]);
    // Every handler sees the chain value of the previous one (b replaced the whole array).
    same(trace.records.filter(r => r.t === 'handler' && r.event === 'context' && r.phase === 'call').map(r => r.before.messages[0].content[0].text),
      ['hello', 'first', 'first', 'replacement from b', 'replacement from b', 'third-sees-replacement']);
    same(requests(trace, 'context')[0].context.messages.map(m => m.content[0].text), ['third-sees-replacement']);
    host.state('chain');
    host.dispose();
  });
  add('host-loop', 'context-sees-failed-response', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe], script: [{ error: 'invalid request: nope' }, { text: 'second' }] });
    await host.session.prompt('first');
    await host.session.prompt('second');
    host.assertConsumed();
    same(requests(trace, 'context').length, 2);
    // The failed assistant response is history: the next context event and payload contain it.
    const second = requests(trace, 'context')[1].context.messages;
    same(second.map(m => [m.role, m.stopReason ?? null]), [['user', null], ['assistant', 'error'], ['user', null]]);
    same(second[1].errorMessage, 'invalid request: nope');
    same(requests(trace, 'before_provider_request')[1].payload.messages.map(m => m.role), ['user', 'assistant', 'user']);
    same(host.session.messages.map(m => [m.role, m.stopReason ?? null]), [['user', null], ['assistant', 'error'], ['user', null], ['assistant', 'stop']]);
    // The failure does not reach the extension error sink; it is a model response.
    same(errors(trace).length, 0);
    host.state('failed response in context');
    host.dispose();
  });
  add('host-loop', 'before-agent-start-message-after-user-message', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ before_agent_start: { message: { customType: 'ba-context', content: 'injected', display: false, details: { from: 'before_agent_start' } }, promptSuffix: ' EXTRA' } }) },
      script: [{ text: 'answer' }] });
    await host.session.prompt('hello');
    host.assertConsumed();
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'custom_message:ba-context', 'message']);
    const entries = host.manager.getEntries();
    same(entries[3].customType, 'ba-context');
    same(entries[3].content, 'injected');
    same(entries[3].details, { from: 'before_agent_start' });
    assert.ok(entries.findIndex(e => e.type === 'custom_message') > entries.findIndex(e => e.type === 'message'));
    // The returned systemPrompt applies to this run only (request 1 sees it).
    assert.ok(requests(trace, 'context')[0].context.systemPrompt.endsWith(' EXTRA'));
    same(handlerCall(trace, 'before_agent_start').length, 1);
    host.state('persisted after user');
    host.dispose();
  });
  add('host-loop', 'before-agent-start-prompt-is-run-scoped', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ before_agent_start: { promptSuffix: ':first-run', times: 1 } }) },
      script: [{ text: 'one' }, { text: 'two' }] });
    await host.session.prompt('first');
    await host.session.prompt('second');
    host.assertConsumed();
    const prompts = requests(trace, 'context').map(r => r.context.systemPrompt);
    same(prompts.length, 2);
    assert.ok(prompts[0].endsWith(':first-run'));
    same(prompts[1], prompts[0].slice(0, -':first-run'.length));
    same(handlerCall(trace, 'before_agent_start').length, 2);
    trace.add('state', { operation: 'run_scoped_prompt', first: prompts[0], second: prompts[1] });
    host.state('run scoped');
    host.dispose();
  });
  add('host-loop', 'input-transform-reaches-session', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ input: { input: { action: 'transform', text: 'transformed text' } } }) },
      script: [{ text: 'answer' }] });
    await host.session.prompt('original text');
    host.assertConsumed();
    const input = handlerCall(trace, 'input');
    same(input.length, 1);
    same(input[0].before.text, 'original text');
    same(input[0].before.streamingBehavior, { $undefined: true });
    same(host.session.messages[0].content[0].text, 'transformed text');
    same(host.manager.getEntries().find(e => e.type === 'message').message.content[0].text, 'transformed text');
    same(requests(trace, 'before_provider_request')[0].payload.messages[0].content[0].text, 'transformed text');
    host.state('transformed');
    host.dispose();
  });
  add('host-loop', 'input-handled-skips-the-run', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ input: { input: { action: 'handled' } } }) },
      script: [] });
    await host.session.prompt('swallowed');
    host.assertConsumed();
    same(handlerCall(trace, 'input').length, 1);
    same(requests(trace, 'context').length, 0);
    same(events(trace, 'agent_start').length, 0);
    same(events(trace, 'agent_settled').length, 0);
    same(host.session.messages, []);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change']);
    host.state('handled');
    host.dispose();
  });
  add('host-loop', 'command-bypasses-input-event', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': JSON.stringify({ points: { input: { input: { action: 'transform', text: 'never used' } } }, commands: { idle: { appendEntry: { type: 'command-action', data: { from: 'command' } } } } }) },
      script: [] });
    await host.session.prompt('/probe idle');
    host.assertConsumed();
    same(handlerCall(trace, 'input').length, 0);
    same(requests(trace, 'context').length, 0);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'custom:command-action', 'custom:probe-command']);
    same(host.manager.getEntries().filter(e => e.type === 'custom').map(e => [e.customType, e.data]), [['command-action', { from: 'command' }], ['probe-command', { args: 'idle', idle: true }]]);
    same(host.session.messages, []);
    host.state('command only');
    host.dispose();
  });

  // ------------------------------------------------------------------ host-queue (EH22)
  add('host-queue', 'send-message-idle-no-trigger', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: { send: { sendMessage: { customType: 'idle-note', content: 'idle body', display: false, details: { n: 1 } } } } }) },
      script: [] });
    await host.session.prompt('/probe send');
    host.assertConsumed();
    same(requests(trace, 'context').length, 0);
    same(events(trace, 'agent_start').length, 0);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'custom_message:idle-note', 'custom:probe-command']);
    const custom = host.manager.getEntries().find(e => e.type === 'custom_message');
    same([custom.customType, custom.content, custom.display, custom.details], ['idle-note', 'idle body', false, { n: 1 }]);
    same(events(trace, 'message_start').map(event => event.message.role), ['custom']);
    same(events(trace, 'message_end').map(event => event.message.role), ['custom']);
    same(host.session.messages.map(m => [m.role, m.customType]), [['custom', 'idle-note']]);
    host.state('idle custom');
    host.dispose();
  });
  add('host-queue', 'send-message-idle-trigger-turn-starts-inline', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: { send: { sendMessage: { customType: 'triggered', content: 'run now', display: false }, sendOptions: { triggerTurn: true } } } }) },
      script: [{ text: 'answer' }] });
    await host.session.prompt('/probe send');
    await host.session.waitForIdle(); // The triggered run is detached from the command; wait for the real loop.
    host.assertConsumed();
    const call = trace.records.findIndex(r => r.t === 'api' && r.method === 'pi.sendMessage' && r.phase === 'call');
    const returned = trace.records.findIndex((r, i) => i > call && r.t === 'api' && r.method === 'pi.sendMessage' && r.phase === 'return');
    // Both indices must exist and be ordered; a -1 would silently make a slice()-based check vacuous.
    assert.ok(call >= 0, 'pi.sendMessage call record exists');
    assert.ok(returned > call, `pi.sendMessage return record exists after the call (${call} -> ${returned})`);
    const started = trace.records.findIndex((r, i) => i > call && i < returned && r.t === 'event' && r.event === 'agent_start' && r.phase === 'call');
    assert.ok(started > call && started < returned, `agent_start(${started}) is dispatched between the pi.sendMessage call(${call}) and return(${returned})`);
    same(requests(trace, 'context').length, 1);
    same(requests(trace, 'context')[0].context.messages.map(m => m.role), ['user']);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'custom:probe-command', 'custom_message:triggered', 'message']);
    host.state('triggered');
    host.dispose();
  });
  add('host-queue', 'send-message-open-response-deferred', 'L2', { script: [{ text: 'answer', pause: 'response', at: 'assistant_update' }] }, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ message_update: { sendMessage: { customType: 'deferred', content: 'end of turn', display: false }, sendOptions: { triggerTurn: false } } }) },
      script: [{ text: 'answer', pause: 'response', at: 'assistant_update' }] });
    const prompt = host.session.prompt('run');
    await beforeCompletion(trace, 'script gate response', host.reached('response'), prompt);
    // The gate is inside the stream: the assistant response has started and its update was dispatched,
    // so the point that queues the message has already run.
    same(host.session.isStreaming, true);
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant']);
    same(events(trace, 'message_update').length, 1);
    same(handlerCall(trace, 'message_update').length, 1);
    // triggerTurn:false is what defers: nothing is in agent state or the session while the response is open.
    const atOpen = openResponse(trace, host, 'assistant_update');
    same(atOpen.rolesInState, ['user']);
    same(atOpen.customMessagesInState, 0);
    same(atOpen.customMessageEntries, 0);
    same(atOpen.steering.count, 0);
    same(atOpen.followUp.count, 0);
    host.resume('response');
    await prompt;
    host.assertConsumed();
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'message', 'custom_message:deferred']);
    // Flushed at turn_end: after the assistant entry, never splitting it.
    assert.ok(host.manager.getEntries().findIndex(e => e.type === 'custom_message') > host.manager.getEntries().findIndex(e => e.type === 'message' && e.message.role === 'assistant'));
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant', 'custom']);
    host.state('deferred');
    host.dispose();
  });
  add('host-queue', 'send-message-streaming-default-steers', 'L2', { script: [{ text: 'first', pause: 'first', at: 'assistant_update' }, { text: 'second' }] }, async trace => {
    const host = await l2(trace, { paths: [probe],
      // Neither triggerTurn nor deliverAs: Pi's `triggerTurn !== false` branch must steer.
      flags: { 'oracle-probe': behavior({ message_update: { sendMessage: { customType: 'default-queued', content: 'no options at all', display: false } } }) },
      script: [{ text: 'first', pause: 'first', at: 'assistant_update' }, { text: 'second' }] });
    const prompt = host.session.prompt('run');
    await beforeCompletion(trace, 'script gate first', host.reached('first'), prompt);
    same(events(trace, 'message_update').length, 1);
    same(handlerCall(trace, 'message_update').length, 1);
    const atOpen = openResponse(trace, host, 'assistant_update');
    same(atOpen.steering, { count: 1, customTypes: ['default-queued'] }); // steered, not deferred and not followUp
    same(atOpen.followUp, { count: 0, customTypes: [] });
    same(atOpen.hasQueuedMessages, true);
    same(atOpen.pendingMessageCount, 0); // AgentSession's own queue is untouched
    same(atOpen.customMessageEntries, 0);
    same(atOpen.customMessagesInState, 0);
    host.resume('first');
    await prompt;
    host.assertConsumed();
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant', 'custom', 'assistant']);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'message', 'custom_message:default-queued', 'message']);
    same(events(trace, 'agent_start').length, 1);
    trace.add('state', { operation: 'entry_order', entries: entryShape(host.manager.getEntries()) });
    host.state('default steered');
    host.dispose();
  });
  add('host-queue', 'send-message-steer-at-open-response', 'L2', { script: [{ text: 'first', pause: 'first', at: 'assistant_start' }, { text: 'second' }] }, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: { steer: { sendMessage: { customType: 'steered', content: 'steer now', display: false }, sendOptions: { deliverAs: 'steer' } } } }) },
      script: [{ text: 'first', pause: 'first', at: 'assistant_start' }, { text: 'second' }] });
    const prompt = host.session.prompt('run');
    await beforeCompletion(trace, 'script gate first', host.reached('first'), prompt);
    // Mid-response: the assistant message_start has been dispatched before the command runs.
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant']);
    same(host.session.isStreaming, true);
    await host.session.prompt('/probe steer');
    const atOpen = openResponse(trace, host, 'assistant_start');
    same(atOpen.steering, { count: 1, customTypes: ['steered'] }); // PA's steering queue, not AgentSession's own queue
    same(atOpen.followUp, { count: 0, customTypes: [] });
    same(atOpen.pendingMessageCount, 0);
    same(atOpen.customMessageEntries, 0);
    same(atOpen.customMessagesInState, 0);
    host.resume('first');
    await prompt;
    host.assertConsumed();
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant', 'custom', 'assistant']);
    same(events(trace, 'agent_start').length, 1);
    same(events(trace, 'agent_settled').length, 1);
    trace.add('state', { operation: 'entry_order', entries: entryShape(host.manager.getEntries()) });
    host.state('steered');
    host.dispose();
  });
  add('host-queue', 'send-message-followup-at-open-response', 'L2', { script: [{ text: 'first', pause: 'first', at: 'assistant_start' }, { text: 'second' }] }, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: { later: { sendMessage: { customType: 'followed', content: 'later', display: false }, sendOptions: { deliverAs: 'followUp' } } } }) },
      script: [{ text: 'first', pause: 'first', at: 'assistant_start' }, { text: 'second' }] });
    const prompt = host.session.prompt('run');
    await beforeCompletion(trace, 'script gate first', host.reached('first'), prompt);
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant']);
    same(host.session.isStreaming, true);
    await host.session.prompt('/probe later');
    const atOpen = openResponse(trace, host, 'assistant_start');
    same(atOpen.followUp, { count: 1, customTypes: ['followed'] });
    same(atOpen.steering, { count: 0, customTypes: [] });
    same(atOpen.hasQueuedMessages, true);
    same(atOpen.pendingMessageCount, 0);
    same(atOpen.customMessageEntries, 0);
    host.resume('first');
    await prompt;
    host.assertConsumed();
    // PA's follow-up queue extends the same run: a second turn, one agent_start, one agent_settled.
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant', 'custom', 'assistant']);
    same(events(trace, 'agent_start').length, 1);
    same(events(trace, 'agent_end').length, 1);
    same(events(trace, 'agent_settled').length, 1);
    trace.add('state', { operation: 'continuation', agentStarts: events(trace, 'agent_start').length, agentEnds: events(trace, 'agent_end').length,
      agentSettled: events(trace, 'agent_settled').length, turns: trace.records.filter(r => r.t === 'handler' && r.event === 'turn_start' && r.phase === 'call').length });
    trace.add('state', { operation: 'entry_order', entries: entryShape(host.manager.getEntries()) });
    host.state('followUp');
    host.dispose();
  });
  add('host-queue', 'send-user-message-streaming-followup', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ message_update: { sendUserMessage: 'queued user text', sendOptions: { deliverAs: 'followUp' } } }) },
      script: [{ text: 'first' }, { text: 'second' }] });
    await host.session.prompt('run');
    host.assertConsumed();
    // The queued user text goes through `input` with the streaming behavior Pi was given.
    same(handlerCall(trace, 'input').map(r => [r.before.text, r.before.source, r.before.streamingBehavior]), [['run', 'interactive', { $undefined: true }], ['queued user text', 'extension', 'followUp']]);
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant', 'user', 'assistant']);
    same(events(trace, 'agent_start').length, 1); // The session-level follow-up queue extends the same run.
    same(errors(trace).length, 0);
    trace.add('state', { operation: 'entry_order', entries: entryShape(host.manager.getEntries()) });
    host.state('user followUp');
    host.dispose();
  });
  add('host-queue', 'send-message-next-turn-lands-after-user', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: { next: { sendMessage: { customType: 'next-turn', content: 'next context', display: false }, sendOptions: { deliverAs: 'nextTurn' } } } }) },
      script: [{ text: 'answer' }] });
    await host.session.prompt('/probe next');
    same(host.manager.getEntries().filter(e => e.type === 'custom_message').length, 0);
    await host.session.prompt('second prompt');
    host.assertConsumed();
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'custom:probe-command', 'message', 'custom_message:next-turn', 'message']);
    const entries = host.manager.getEntries();
    assert.ok(entries.findIndex(e => e.type === 'custom_message') > entries.findIndex(e => e.type === 'message'));
    same(entries.filter(e => e.type === 'custom_message').map(e => e.customType), ['next-turn']);
    same(handlerCall(trace, 'context')[0].before.messages.map(m => [m.role, m.customType ?? null]), [['user', null], ['custom', 'next-turn']]);
    same(requests(trace, 'context')[0].context.messages.map(m => m.role), ['user', 'user']);
    host.state('nextTurn');
    host.dispose();
  });
  add('host-queue', 'agent-busy-text-inside-agent-end', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': behavior({ agent_end: { sendUserMessage: 'too early' } }) },
      script: [{ text: 'answer' }] });
    await host.session.prompt('hello');
    host.assertConsumed();
    same(errors(trace).map(e => [e.extensionPath, e.event, e.error]), [['<runtime>', 'send_user_message', "Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message."]]);
    // Where exactly does the rejection surface? The detached sendUserMessage dispatches `input`
    // inside the agent_end handler, the handler returns before that nested dispatch settles, and the
    // AgentBusy error is reported AFTER the whole agent_end dispatch returns, just before
    // agent_settled. All four positions are measured, not assumed.
    const at = (from, predicate) => trace.records.findIndex((record, index) => index >= from && predicate(record));
    const endCall = at(0, r => r.t === 'event' && r.event === 'agent_end' && r.phase === 'call');
    const endHandlerReturn = at(endCall, r => r.t === 'handler' && r.event === 'agent_end' && r.phase === 'return');
    const nestedInputCall = at(endCall, r => r.t === 'event' && r.event === 'emitInput' && r.phase === 'call');
    const nestedInputReturn = at(nestedInputCall, r => r.t === 'event' && r.event === 'emitInput' && r.phase === 'return');
    const endReturn = at(endHandlerReturn, r => r.t === 'event' && r.event === 'agent_end' && r.phase === 'return');
    const errorIndex = at(endReturn, r => r.t === 'err');
    const settled = at(errorIndex, r => r.t === 'msg' && r.event.type === 'agent_settled');
    assert.ok(endCall >= 0 && endCall < nestedInputCall, 'the nested input dispatch starts inside the handler');
    assert.ok(nestedInputCall < endHandlerReturn && endHandlerReturn < nestedInputReturn, 'the handler returns before the nested dispatch settles');
    assert.ok(nestedInputReturn < endReturn, 'agent_end dispatch returns after the nested dispatch');
    assert.ok(endReturn < errorIndex && errorIndex < settled, 'the AgentBusy error follows the agent_end dispatch and precedes agent_settled');
    // Two recording mechanisms: the handler returns synchronously (the probe neither awaits nor
    // returns sendUserMessage), so its `return` record is written by finish(result) in that same
    // step; the `err` record is written synchronously by the onError sink binding. The order below
    // is the order of those records, not the synchronous instant of the nested rejection.
    trace.add('state', { operation: 'agent_busy_boundary', observations: 'the synchronous handler return record and the synchronous onError sink call',
      inputCallRecordInsideEndHandlerWindow: endCall < nestedInputCall,
      endHandlerReturnRecordBeforeInputReturnRecord: endHandlerReturn < nestedInputReturn,
      errorRecordAfterEndReturnRecord: endReturn < errorIndex,
      errorRecordBeforeAgentSettledRecord: errorIndex < settled });
    same(events(trace, 'agent_settled').length, 1);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'message']);
    same(host.session.messages.map(m => m.role), ['user', 'assistant']);
    host.state('agent busy');
    host.dispose();
  });
  add('host-queue', 'append-entry-at-open-response', 'L2', { script: [{ text: 'answer', pause: 'response', at: 'assistant_start' }] }, async trace => {
    const host = await l2(trace, { paths: [probe],
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: { note: { appendEntry: { type: 'during-response', data: { point: 'open response' } } } } }) },
      script: [{ text: 'answer', pause: 'response', at: 'assistant_start' }] });
    const prompt = host.session.prompt('run');
    await beforeCompletion(trace, 'script gate response', host.reached('response'), prompt);
    // Mid-response: the assistant message_start has been dispatched, its entry has not.
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant']);
    same(host.session.isStreaming, true);
    await host.session.prompt('/probe note');
    // appendEntry is immediate, unlike sendMessage: the custom entry exists while streaming, before
    // the assistant entry it will precede.
    const atOpen = openResponse(trace, host, 'assistant_start');
    same(atOpen.customMessageEntries, 0);
    same(atOpen.steering.count, 0);
    same(atOpen.followUp.count, 0);
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'custom:during-response', 'custom:probe-command']);
    host.resume('response');
    await prompt;
    host.assertConsumed();
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'custom:during-response', 'custom:probe-command', 'message']);
    same(host.manager.getEntries().filter(e => e.type === 'custom')[0].data, { point: 'open response' });
    same(trace.records.filter(r => r.t === 'state' && r.event?.type === 'entry_appended').map(r => r.event.entry.customType), ['during-response', 'probe-command']); // l2 records entry_appended as a state record.
    host.state('append at open response');
    host.dispose();
  });
  add('host-queue', 'no-split-assistant-entry-with-tool-call', 'L2', {}, async trace => {
    const host = await l2(trace, { paths: [probe], tools: ['probe-echo'],
      flags: { 'oracle-probe': behavior({ message_start: { whenRole: 'assistant', sendMessage: { customType: 'deferred-tool-turn', content: 'after the batch', display: false }, sendOptions: { triggerTurn: false } } }) },
      script: [{ calls: [{ name: 'probe-echo', args: { value: 'v' } }] }, { text: 'done' }] });
    await host.session.prompt('use the tool');
    host.assertConsumed();
    // The custom message lands after assistant + toolResult, never between the call and its result.
    same(entryShape(host.manager.getEntries()), ['model_change', 'thinking_level_change', 'message', 'message', 'message', 'custom_message:deferred-tool-turn', 'message']);
    const entries = host.manager.getEntries();
    same(entries.filter(e => e.type === 'message').map(e => e.message.role), ['user', 'assistant', 'toolResult', 'assistant']);
    assert.ok(entries.findIndex(e => e.type === 'custom_message') > entries.findIndex(e => e.type === 'message' && e.message.role === 'toolResult'));
    assert.ok(entries.findIndex(e => e.type === 'custom_message') < entries.findIndex(e => e.type === 'message' && e.message.role === 'assistant' && e.message.stopReason === 'stop'));
    same(events(trace, 'message_start').map(event => event.message.role), ['user', 'assistant', 'toolResult', 'custom', 'assistant']);
    host.state('batch intact');
    host.dispose();
  });

  // ------------------------------------------------------------------ host-replay (EH23)
  add('host-replay', 'details-round-trip-in-entries-and-on-disk', 'L2', {}, async trace => {
    pinClock();
    const { SessionManager } = await pi('core/session-manager.js');
    const details = { nested: { list: [1, 2, 3], flag: true }, nil: null, text: 'kept' };
    const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'replay-details'));
    const host = await l2(trace, { paths: [probe], manager,
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: {
        send: { sendMessage: { customType: 'with-details', content: 'body', display: true, details } },
        entry: { appendEntry: { type: 'custom-entry', data: details } },
      } }) }, script: [{ text: 'saved' }] });
    await host.session.prompt('/probe send');
    await host.session.prompt('/probe entry');
    await host.session.prompt('flush the session to disk'); // Pi writes the file with the first assistant message.
    host.assertConsumed();
    const custom = host.manager.getEntries().find(e => e.type === 'custom_message');
    const entry = host.manager.getEntries().find(e => e.type === 'custom' && e.customType === 'custom-entry');
    same(custom.details, details);
    same(entry.data, details);
    const file = host.manager.getSessionFile();
    same(existsSync(file), true);
    host.dispose();
    const reopened = recordReopened(trace, SessionManager.open(file));
    const lines = sessionLines(file);
    trace.add('fs', { operation: 'readSession', file, entries: lines.map(l => (l.type === 'message' ? { type: l.type, role: l.message.role } : l)) });
    same(reopened.getEntries().find(e => e.type === 'custom_message').details, details);
    same(reopened.getEntries().find(e => e.type === 'custom' && e.customType === 'custom-entry').data, details);
    same(reopened.getEntries().find(e => e.type === 'custom_message').display, true);
  });
  add('host-replay', 'custom-type-survives-disk-resume', 'L2', {}, async trace => {
    pinClock();
    const { SessionManager } = await pi('core/session-manager.js');
    const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'replay-custom-type'));
    const saved = await l2(trace, { paths: [probe], manager,
      flags: { 'oracle-probe': behavior({ before_agent_start: { message: { customType: 'owned-context', content: 'owned body', display: false, details: { owner: 'probe' } } } }) },
      script: [{ text: 'saved' }] });
    await saved.session.prompt('hello');
    saved.assertConsumed();
    const file = manager.getSessionFile();
    saved.dispose();
    const reopened = recordReopened(trace, SessionManager.open(file));
    same(reopened.getEntries().filter(e => e.type === 'custom_message').map(e => [e.customType, e.content, e.display, e.details]), [['owned-context', 'owned body', false, { owner: 'probe' }]]);
    const resumed = await l2(trace, { paths: [probe], manager: reopened,
      flags: { 'oracle-probe': behavior({ context: { returnMessages: true } }) }, script: [{ text: 'continued' }] });
    same(resumed.session.messages.map(m => [m.role, m.customType ?? null]), [['user', null], ['custom', 'owned-context'], ['assistant', null]]);
    same(resumed.session.messages[1].details, { owner: 'probe' });
    await resumed.session.prompt('again');
    resumed.assertConsumed();
    const restored = handlerCall(trace, 'context').at(-1).before.messages;
    same(restored.filter(m => m.role === 'custom').map(m => [m.customType, m.content]), [['owned-context', 'owned body']]);
    same(restored.filter(m => m.role === 'custom').map(m => m.details), [{ owner: 'probe' }]);
    const payload = requests(trace, 'before_provider_request').at(-1).payload.messages;
    same(payload.filter(m => m.role === 'user').length, 3);
    same(payload.map(m => [m.role, m.content?.[0]?.text ?? '']), [['user', 'hello'], ['user', 'owned body'], ['assistant', 'saved'], ['user', 'again']]);
    same(payload.some(m => Object.hasOwn(m, 'customType')), false);
    resumed.state('resumed');
    resumed.dispose();
  });
  add('host-replay', 'payload-metadata-keys-survive-round-trip', 'L2', {}, async trace => {
    pinClock();
    const { SessionManager } = await pi('core/session-manager.js');
    // `timestamp`, `startTimestamp` and `stack` are stripped as HOST metadata, but these live inside
    // extension-owned payloads and must round trip verbatim.
    const details = { timestamp: 'customer-authored', startTimestamp: 7, stack: 'not-a-host-stack', nested: { timestamp: 'nested-value' } };
    const data = { timestamp: 0, startTimestamp: null, stack: ['one', 'two'] };
    const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'replay-metadata-keys'));
    const host = await l2(trace, { paths: [probe], manager,
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: {
        send: { sendMessage: { customType: 'meta-keys', content: 'body', display: false, details } },
        entry: { appendEntry: { type: 'meta-keys-entry', data } },
      } }) }, script: [{ text: 'saved' }] });
    await host.session.prompt('/probe send');
    await host.session.prompt('/probe entry');
    await host.session.prompt('flush the session to disk');
    host.assertConsumed();
    const live = host.manager.getEntries().find(e => e.type === 'custom_message');
    same(live.details, details);
    same(host.manager.getEntries().find(e => e.type === 'custom' && e.customType === 'meta-keys-entry').data, data);
    const file = host.manager.getSessionFile();
    host.dispose();
    const reopened = recordReopened(trace, SessionManager.open(file));
    same(reopened.getEntries().find(e => e.type === 'custom_message').details, details);
    same(reopened.getEntries().find(e => e.type === 'custom' && e.customType === 'meta-keys-entry').data, data);
    trace.add('state', { operation: 'metadata_keys', details: reopened.getEntries().find(e => e.type === 'custom_message').details,
      data: reopened.getEntries().find(e => e.type === 'custom' && e.customType === 'meta-keys-entry').data });
  });
  add('host-replay', 'payload-literals-do-not-collide-with-placeholders', 'L2', {}, async trace => {
    pinClock();
    const { SessionManager } = await pi('core/session-manager.js');
    // A payload carries a literal "$id1" and "$CWD/x" next to the LIVE session id and the LIVE cwd.
    // Inside extension-owned payloads one tokenizing pass runs over the raw value: recognized values
    // become delimited tokens, every other "$" becomes "$$", so all four stay distinguishable.
    const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'replay-placeholders'));
    const host = await l2(trace, { paths: [probe], manager,
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: {
        send: { sendMessage: { customType: 'placeholder-keys', content: 'body', display: false, runtime: 'details' } },
        entry: { appendEntry: { type: 'placeholder-entry', runtime: true } },
      } }) }, script: [{ text: 'saved' }] });
    await host.session.prompt('/probe send');
    await host.session.prompt('/probe entry');
    await host.session.prompt('flush the session to disk');
    host.assertConsumed();
    const sessionId = host.manager.getSessionId();
    const liveDetails = host.manager.getEntries().find(e => e.type === 'custom_message').details;
    const liveData = host.manager.getEntries().find(e => e.type === 'custom' && e.customType === 'placeholder-entry').data;
    // Live values are untouched by the recorder: two distinct ids and two distinct paths.
    same([liveDetails.id, liveDetails.literalId, liveData.id, liveData.literalId], [sessionId, '$id1', sessionId, '$id1']);
    same([liveDetails.path, liveDetails.literalPath, liveData.path, liveData.literalPath], [join(cwd, 'x'), '$CWD/x', join(cwd, 'x'), '$CWD/x']);
    // The cwd contains a space, so the complete file URL (percent-encoded) and "file://" + the raw
    // path are DIFFERENT live strings; they must stay different in the recording.
    const urlHref = pathToFileURL(cwd).href, urlRaw = 'file://' + cwd;
    same([urlHref === urlRaw, urlHref, urlRaw], [false, urlHref, urlRaw]);
    same([liveDetails.urlHref, liveDetails.urlRaw, liveData.urlHref, liveData.urlRaw], [urlHref, urlRaw, urlHref, urlRaw]);
    const file = host.manager.getSessionFile();
    host.dispose();
    const reopened = recordReopened(trace, SessionManager.open(file));
    same([reopened.getEntries().find(e => e.type === 'custom_message').details.id, reopened.getEntries().find(e => e.type === 'custom_message').details.literalId], [sessionId, '$id1']);
    // ... and the recorded form keeps four distinct strings: "${id1}"/"${CWD}/x" for the live values,
    // "$${id1}"/"$${CWD}/x" for the extension's literals.
    const entryRecord = trace.records.filter(r => r.t === 'entry' && r.entry?.type === 'custom_message' && r.entry.customType === 'placeholder-keys').at(-1).entry;
    same([entryRecord.details.id, entryRecord.details.literalId, entryRecord.details.literalToken, entryRecord.details.path, entryRecord.details.literalPath],
      ['${id1}', '$$id1', '$${id1}', '${CWD}/x', '$$CWD/x']);
    same([entryRecord.details.id === entryRecord.details.literalId, entryRecord.details.id === entryRecord.details.literalToken, entryRecord.details.path === entryRecord.details.literalPath], [false, false, false]);
    const dataRecord = trace.records.filter(r => r.t === 'entry' && r.entry?.customType === 'placeholder-entry').at(-1).entry.data;
    same([dataRecord.id, dataRecord.literalId, dataRecord.literalToken, dataRecord.path, dataRecord.literalPath], ['${id1}', '$$id1', '$${id1}', '${CWD}/x', '$$CWD/x']);
    // The API CALL record is an extension payload too: pi.appendEntry(customType, data) records its
    // data argument with the same encoding (not the non-opaque substitution).
    const callRecord = trace.records.filter(r => r.t === 'api' && r.method === 'pi.appendEntry' && r.phase === 'call' && r.args?.[0] === 'placeholder-entry').at(-1);
    same([callRecord.args[1].id, callRecord.args[1].literalId, callRecord.args[1].literalToken, callRecord.args[1].path, callRecord.args[1].literalPath],
      ['${id1}', '$$id1', '$${id1}', '${CWD}/x', '$$CWD/x']);
    // Distinct tokens for the two URL forms, in the entry, the data record and both API arguments.
    same([entryRecord.details.urlHref, entryRecord.details.urlRaw], ['${CWD_URL}', 'file://${CWD}']);
    same([dataRecord.urlHref, dataRecord.urlRaw], ['${CWD_URL}', 'file://${CWD}']);
    same([callRecord.args[1].urlHref, callRecord.args[1].urlRaw], ['${CWD_URL}', 'file://${CWD}']);
    same([entryRecord.details.urlHref === entryRecord.details.urlRaw, callRecord.args[1].urlHref === callRecord.args[1].urlRaw], [false, false]);
    const sendCall = trace.records.filter(r => r.t === 'api' && r.method === 'pi.sendMessage' && r.phase === 'call').at(-1);
    same([sendCall.args[0].details.id, sendCall.args[0].details.literalId, sendCall.args[0].details.literalToken], ['${id1}', '$$id1', '$${id1}']);
    same([sendCall.args[0].details.urlHref, sendCall.args[0].details.urlRaw], ['${CWD_URL}', 'file://${CWD}']);
    // Recorded from the LIVE values: feeding already-normalized strings through normalize again would
    // tokenize/escape them a second time (the entry records above are the authoritative form).
    trace.add('state', { operation: 'payload_placeholders', details: liveDetails, data: liveData });
  });
  add('host-replay', 'payload-token-boundaries-and-sentinels', 'L2', {}, async trace => {
    pinClock();
    const { SessionManager } = await pi('core/session-manager.js');
    const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'replay-tokens'));
    const host = await l2(trace, { paths: [probe], manager,
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: { entry: { appendEntry: { type: 'token-entry', runtime: true } } } }) },
      script: [{ text: 'saved' }] });
    // Enough tracked ids that "${id11}" exists next to "${id1}".
    for (let i = 0; i < 8; i++) await host.session.prompt('/probe entry');
    await host.session.prompt('flush the session to disk');
    host.assertConsumed();
    const live = host.manager.getEntries().filter(e => e.type === 'custom' && e.customType === 'token-entry').at(-1).data;
    same(live.colliding, host.manager.getSessionId() + '1'); // raw: session id immediately followed by a digit
    same(Number.isInteger(live.undef), false);
    // Live records: the API call argument and the persisted entry, both before any disk round trip.
    const liveEntry = trace.records.filter(r => r.t === 'entry' && r.entry?.customType === 'token-entry').at(-1).entry.data;
    const callRecord = trace.records.filter(r => r.t === 'api' && r.method === 'pi.appendEntry' && r.phase === 'call' && r.args?.[0] === 'token-entry').at(-1).args[1];
    const file = host.manager.getSessionFile();
    host.dispose();
    recordReopened(trace, SessionManager.open(file));
    const reopenedEntry = trace.records.filter(r => r.t === 'entry' && r.operation === 'reopen' && r.entry?.customType === 'token-entry').at(-1).entry.data;
    for (const form of [liveEntry, callRecord, reopenedEntry]) {
      // Token boundaries: the real eleventh id records as "${id11}", while "id1 followed by a literal 1"
      // records as "${id1}1" and stays a different string.
      same(form.colliding, '${id1}1');
      same(form.ids.includes('${id11}'), true);
      same(form.ids.includes('${id1}1'), false);
      same(form.colliding === '${id11}', false);
    }
    // Sentinels: an absent value, a literal look-alike string and a literal look-alike object are three
    // different recordings (the sentinel key is "$undefined"; payload keys are "$"-escaped). Asserted on
    // the records that still carry the live value: JSON drops undefined-valued keys on disk, which is
    // Pi's own serialization, so the reopened entry legitimately has no "undef".
    for (const form of [liveEntry, callRecord]) {
      same(form.undef, { $undefined: true });
      same(form.literalSentinel, '$$undefined');
      same(form.literalObject, { $$undefined: true });
      same([JSON.stringify(form.undef) === JSON.stringify(form.literalObject), form.literalSentinel === '$undefined'], [false, false]);
    }
    same(Object.hasOwn(reopenedEntry, 'undef'), false);
    // The encoder itself: typed sentinels never collide with JSON look-alikes, object keys and Map
    // keys go through the same encoder as values, Error name/message are encoded too, and a shape
    // that cannot be encoded unambiguously throws a NAMED error instead of degrading silently.
    const encode = value => trace.normalize(value, '', new Set(), true);
    const refused = value => { try { encode(value); return 'encoded'; } catch (error) { return error.name; } };
    const sessionId = host.manager.getSessionId();
    const idToken = '${' + trace.ids.get(sessionId).slice(1) + '}';
    const encoded = { numbers: encode({ nan: NaN, inf: Infinity, ninf: -Infinity, nzero: -0, zero: 0, nil: null }),
      map: encode(new Map([[sessionId, 'value']])), set: encode(new Set(['a', 'b'])),
      error: encode(Object.assign(new Error(`at ${cwd}`), { code: 'E1' })), key: encode({ [sessionId]: true }) };
    same(encoded.numbers, { nan: { $number: 'NaN' }, inf: { $number: 'Infinity' }, ninf: { $number: '-Infinity' }, nzero: { $number: '-0' }, zero: 0, nil: null });
    same([encoded.map, encoded.set], [{ $map: [[idToken, 'value']] }, { $set: ['a', 'b'] }]);
    same(encoded.error, { $error: { name: 'Error', message: 'at ${CWD}', code: 'E1' } });
    same(encoded.key, { [idToken]: true });
    const refusals = [new Date(0), Symbol('x'), [, 1], new (class Shape {})()].map(refused);
    same(refusals, ['OpaqueEncodeError', 'OpaqueEncodeError', 'OpaqueEncodeError', 'OpaqueEncodeError']);
    const selfError = new Error('loop'); selfError.self = selfError;
    same([encode(selfError).$error.self, encode({ $undefined: true })], [{ $circular: true }, { $$undefined: true }]);
    // Loud failure: a real trace records the named error (finish() turns a non-empty recorderErrors
    // into a failed run) instead of silently dropping the payload.
    const probeTrace = new Trace('encoder refusal');
    let loud; try { probeTrace.add('state', { data: new Date(0) }); } catch (error) { loud = error; }
    same([loud?.name, probeTrace.recorderErrors.map(error => error.name)], ['OpaqueEncodeError', ['OpaqueEncodeError']]);
    probeTrace.recorderErrors.length = 0; await probeTrace.finish(); // clears only the throwaway watchdog
    trace.add('state', { operation: 'encoder_guarantees', numbers: encoded.numbers, map: encoded.map, set: encoded.set, error: encoded.error, key: encoded.key, refusals });
    trace.add('state', { operation: 'token_boundaries', colliding: liveEntry.colliding, eleventh: liveEntry.ids.find(id => id === '${id11}'),
      undef: liveEntry.undef, literalSentinel: liveEntry.literalSentinel, literalObject: liveEntry.literalObject, reopenedHasUndef: Object.hasOwn(reopenedEntry, 'undef') });
  });
  add('host-replay', 'payload-prototype-keys-survive', 'L2', {}, async trace => {
    pinClock();
    const { SessionManager } = await pi('core/session-manager.js');
    // JSON.parse keeps "__proto__" as an own data property, so these are real payload keys.
    const protoDetails = JSON.parse('{"__proto__":{"marker":1},"constructor":"own-constructor","toString":"own-toString","toStringLike":{"nested":"value"}}');
    const protoData = JSON.parse('{"__proto__":{"marker":2},"constructor":{"name":"own"},"toString":7}');
    const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'replay-proto'));
    const host = await l2(trace, { paths: [probe], manager,
      flags: { 'oracle-probe': JSON.stringify({ points: {}, commands: {
        send: { sendMessage: { customType: 'proto-keys', content: 'body', display: false, details: protoDetails } },
        entry: { appendEntry: { type: 'proto-keys-entry', data: protoData } },
      } }) }, script: [{ text: 'saved' }] });
    await host.session.prompt('/probe send');
    await host.session.prompt('/probe entry');
    await host.session.prompt('flush the session to disk');
    host.assertConsumed();
    const shape = value => [Object.keys(value).sort(), Object.getOwnPropertyDescriptor(value, '__proto__')?.value ?? null, Object.getPrototypeOf(value) === Object.prototype];
    const liveDetails = host.manager.getEntries().find(e => e.type === 'custom_message').details;
    const liveData = host.manager.getEntries().find(e => e.type === 'custom' && e.customType === 'proto-keys-entry').data;
    same(shape(liveDetails), [['__proto__', 'constructor', 'toString', 'toStringLike'], { marker: 1 }, true]);
    same(shape(liveData), [['__proto__', 'constructor', 'toString'], { marker: 2 }, true]);
    const file = host.manager.getSessionFile();
    host.dispose();
    const reopened = recordReopened(trace, SessionManager.open(file));
    const reopenedDetails = reopened.getEntries().find(e => e.type === 'custom_message').details;
    const reopenedData = reopened.getEntries().find(e => e.type === 'custom' && e.customType === 'proto-keys-entry').data;
    same(shape(reopenedDetails), [['__proto__', 'constructor', 'toString', 'toStringLike'], { marker: 1 }, true]);
    same(shape(reopenedData), [['__proto__', 'constructor', 'toString'], { marker: 2 }, true]);
    // The recorded form keeps every own key, in the payload's insertion order, and its prototype is
    // untouched. The expected key list is FIXED, so a dropped key cannot also vanish from the check.
    for (const [recorded, expectedKeys] of [[trace.records.filter(r => r.t === 'entry' && r.entry?.customType === 'proto-keys').at(-1).entry.details,
      ['__proto__', 'constructor', 'toString', 'toStringLike']],
    [trace.records.filter(r => r.t === 'entry' && r.entry?.customType === 'proto-keys-entry').at(-1).entry.data, ['__proto__', 'constructor', 'toString']]]) {
      same(Object.keys(recorded), expectedKeys);
      same(Object.getPrototypeOf(recorded) === Object.prototype, true);
      const json = JSON.parse(JSON.stringify(recorded)); // what a reference file actually contains
      same(Object.hasOwn(json, '__proto__'), true);
      same(Object.getOwnPropertyDescriptor(json, '__proto__').value, Object.values(recorded)[0]);
    }
    const readBack = JSON.parse(JSON.stringify(trace.records.filter(r => r.t === 'entry' && r.entry?.customType === 'proto-keys').at(-1).entry.details));
    same([readBack.__proto__, readBack.constructor, readBack.toString], [{ marker: 1 }, 'own-constructor', 'own-toString']);
    trace.add('state', { operation: 'prototype_keys', keys: Object.keys(readBack), proto: readBack.__proto__ });
  });
  add('host-replay', 'custom-entry-hidden-from-replayed-messages', 'L2', {}, async trace => {
    pinClock();
    const { SessionManager } = await pi('core/session-manager.js');
    const manager = SessionManager.create(cwd, join(sandbox, 'sessions', 'replay-hidden'));
    const saved = await l2(trace, { paths: [probe], manager,
      flags: { 'oracle-probe': JSON.stringify({ points: { agent_start: { appendEntry: { type: 'pz.events', data: { hidden: true } } } }, commands: {} }) },
      script: [{ text: 'saved' }] });
    await saved.session.prompt('hello');
    saved.assertConsumed();
    const file = manager.getSessionFile();
    saved.dispose();
    const reopened = recordReopened(trace, SessionManager.open(file));
    same(reopened.getEntries().map(e => (e.type === 'custom' ? `${e.type}:${e.customType}` : e.type === 'message' ? `message:${e.message.role}` : e.type)),
      ['model_change', 'thinking_level_change', 'custom:pz.events', 'message:user', 'message:assistant']);
    const resumed = await l2(trace, { paths: [probe], manager: reopened,
      flags: { 'oracle-probe': behavior({ context: { times: 1 } }) }, script: [{ text: 'continued' }] });
    // A custom entry is stored, but it is not an agent message: replay never feeds it to the model.
    same(resumed.manager.getEntries().filter(e => e.type === 'custom').map(e => [e.customType, e.data]), [['pz.events', { hidden: true }]]);
    same(resumed.session.messages.map(m => m.role), ['user', 'assistant']);
    await resumed.session.prompt('again');
    resumed.assertConsumed();
    same(requests(trace, 'context').at(-1).context.messages.map(m => m.role), ['user', 'assistant', 'user']);
    resumed.state('hidden custom entry');
    resumed.dispose();
  });
}

// Comparator-only semantic mutations: each listed deviation must make the SAME byte comparator fail.
export function negativeControl(group, cases, compare) {
  const changed = structuredClone(cases);
  let target, deviation;
  const choose = id => { target = changed.find(c => c.id === id); assert.ok(target, `negative control missing ${id}`); return target.trace; };
  switch (group) {
    case 'host-retry': {
      const trace = choose('retry-then-success'); deviation = 'drop the agent_start emitted for the retried run';
      const starts = trace.reduce((acc, record, index) => { if (record.t === 'msg' && record.event.type === 'agent_start') acc.push(index); return acc; }, []);
      const end = trace.findIndex(r => r.t === 'msg' && r.event.type === 'agent_end');
      assert.equal(starts.length, 2, 'the retried prompt has two agent_start records');
      assert.ok(starts[0] < end && starts[1] > end, 'the dropped record is the retried run\'s agent_start, after the first agent_end');
      trace.splice(starts[1], 1); trace.forEach((r, i) => { r.i = i; }); break;
    }
    case 'host-loop': {
      const trace = choose('context-clone-isolation'); deviation = 'let a context mutation reach agent state';
      trace.find(r => r.t === 'state' && r.operation === 'clone_isolation').sessionText = 'mutated inside context'; break;
    }
    case 'host-queue': {
      // The stated deviation is persistence AT the open-response boundary, so the mutated fact is the
      // gate record itself: claim the deferred message was already a custom_message entry.
      const trace = choose('send-message-open-response-deferred'); deviation = 'persist the deferred custom message immediately';
      const atOpen = trace.find(r => r.t === 'state' && r.operation === 'open_response');
      assert.equal(atOpen.customMessageEntries, 0, 'the recorded open-response gate has no custom_message entry');
      atOpen.customMessageEntries = 1; break;
    }
    case 'host-replay': {
      const trace = choose('custom-type-survives-disk-resume'); deviation = 'flatten a replayed custom_message to a plain prompt';
      const seen = trace.filter(r => r.t === 'handler' && r.event === 'context' && r.phase === 'call').at(-1).before.messages.find(m => m.role === 'custom');
      seen.role = 'user'; delete seen.customType; seen.content = 'flattened'; break;
    }
    default: assert.fail(`negative control missing for ${group}`);
  }
  // Same comparator as --check: the mutated text must be rejected.
  assert.throws(() => compare(JSON.stringify(changed), JSON.stringify(cases), `negative-control:${group}`), /byte mismatch/);
  return { kind: 'comparator-mutation', case: target.id, deviation, rejected: true };
}
