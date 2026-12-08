// Execute the real mode sinks, not copies of their formatting expressions.
// RPC is deliberately stopped at its bind seam, BEFORE its forever input loop.
import assert from 'node:assert/strict';
import { pi } from './lib.mjs';
export async function renderErrors(mode, trace, errors) {
  if (mode === 'tui') {
    const { InteractiveMode } = await pi('modes/interactive/interactive-mode.js');
    const { initTheme } = await pi('modes/interactive/theme/theme.js');
    initTheme('dark', false);
    const receiver = {
      chatContainer: { addChild: component => trace.add('ui', { method: 'chatContainer.addChild', lines: component.render(1000) }) },
      ui: { requestRender: () => trace.add('ui', { method: 'requestRender' }) },
    };
    // Normalize before Pi constructs Text: render() wraps/pads using the input width
    // (pi-tui/dist/components/text.js:51-72). Replacing paths after render is too late.
    // Keep an absent stack undefined; trace.normalize(undefined) is a trace value, not a string.
    const text = value => typeof value === 'string' ? trace.normalize(value) : value;
    for (const error of errors) InteractiveMode.prototype.showExtensionError.call(receiver, text(error.extensionPath), text(error.error), text(error.stack));
    return;
  }
  const { restoreStdout, flushRawStdout } = await pi('core/output-guard.js');
  const originalOut = process.stdout.write;
  const originalErr = process.stderr.write;
  const output = [];
  function capture(stream) {
    return (chunk, encodingOrCallback, callback) => {
      if (String(chunk)) output.push({ stream, text: String(chunk) });
      (typeof encodingOrCallback === 'function' ? encodingOrCallback : callback)?.();
      return true;
    };
  }
  process.stdout.write = capture('stdout');
  process.stderr.write = capture('stderr');
  const stop = new Error('oracle RPC bind boundary');
  let bound = false;
  const session = {
    bindExtensions: async bindings => {
      bound = true;
      trace.add('state', { mode: bindings.mode, hasUI: !!bindings.uiContext });
      for (const error of errors) bindings.onError(error);
      if (mode === 'rpc') throw stop;
    },
    subscribe: () => () => {}, agent: { subscribe: () => () => {} },
    sessionManager: { getHeader: () => undefined }, state: { messages: [] },
  };
  const host = { session, setRebindSession: () => {}, dispose: async () => trace.add('state', { operation: 'mode_dispose' }) };
  try {
    if (mode === 'rpc') {
      const { runRpcMode } = await pi('modes/rpc/rpc-mode.js');
      await assert.rejects(runRpcMode(host), error => error === stop);
    } else {
      const { runPrintMode } = await pi('modes/print-mode.js');
      assert.equal(await runPrintMode(host, { mode: mode === 'json' ? 'json' : 'text' }), 0);
    }
    await flushRawStdout();
  } finally {
    restoreStdout();
    process.stdout.write = originalOut;
    process.stderr.write = originalErr;
  }
  assert.ok(bound);
  for (const record of output) trace.add('err', { source: 'mode', mode, ...record });
}
