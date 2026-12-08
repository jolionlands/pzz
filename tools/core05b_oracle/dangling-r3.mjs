// Installed Pi's real write executor, only a fresh synthetic worktree fixture.
// Contract: dist/core/tools/write.js:19-20,44-45 propagates recursive mkdir's
// rejection before writeFile. macOS uses a directory symlink; Windows a junction.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { pathToFileURL } from 'node:url';
const fixture = fs.mkdtempSync(path.resolve('tools/core05b_oracle/.dangling-r3-'));
const saved = { HOME: process.env.HOME, USERPROFILE: process.env.USERPROFILE };
process.env.HOME = fixture; process.env.USERPROFILE = fixture;
try {
  assert.equal(os.homedir(), fixture);
  const workspace = path.join(fixture, 'workspace');
  const missing = path.join(fixture, 'must-not-appear');
  fs.mkdirSync(workspace);
  fs.symlinkSync(missing, path.join(workspace, 'link'), process.platform === 'win32' ? 'junction' : 'dir');
  const installed = path.resolve('.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent/dist/core/tools/write.js');
  const { createWriteTool } = await import(pathToFileURL(installed).href);
  const tool = createWriteTool(workspace);
  const code = process.platform === 'darwin' ? 'ENOTDIR' : 'ENOENT';
  await assert.rejects(tool.execute('synthetic', { path: 'link/new/file.txt', content: 'synthetic' }, undefined, undefined, { cwd: workspace }), { code });
  assert.equal(fs.existsSync(missing), false);
  console.log(`c05b-r3 dangling oracle: 2 passed; 0 failed; Node ${process.version}; ${process.platform}; ${code}`);
} finally {
  for (const [key, value] of Object.entries(saved)) value === undefined ? delete process.env[key] : process.env[key] = value;
  fs.rmSync(fixture, { recursive: true, force: true });
}
