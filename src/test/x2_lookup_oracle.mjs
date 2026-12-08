// Raw Node witness, NOT a full Pi execCommand oracle: the snapshot module's
// cross-spawn dependency is unavailable here. Pi core/exec.js:11-16 calls this
// spawn inside a Promise executor; synchronous throws reject that Promise,
// whereas its :65-71 handler maps asynchronous child errors to code one.
// Run with .parity-notes/oracle/node, not the system Node. Darwin receipt only.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';

const command = `${process.cwd()}/${'x'.repeat(300)}/missing`;
const observed = await new Promise((resolve, reject) => {
    let child;
    try { child = spawn(command, [], { shell: false, stdio: 'ignore' }); }
    catch (error) { resolve({ phase: 'throw', code: error.code }); return; }
    child.once('error', error => resolve({ phase: 'event', code: error.code }));
    child.once('spawn', () => { child.kill(); reject(new Error('UnexpectedSpawn')); });
});
assert.equal(process.platform, 'darwin');
assert.deepEqual(observed, { phase: 'throw', code: 'ENAMETOOLONG' });
console.log(JSON.stringify({ node: process.version, platform: process.platform, observed }));
