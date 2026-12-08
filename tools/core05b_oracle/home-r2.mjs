// Pi home call-site contract; only fresh fixtures below this worktree are touched.
// Run: .parity-notes/oracle/node tools/core05b_oracle/home-r2.mjs
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { homedir } from 'node:os';
import { pathToFileURL } from 'node:url';

const fixture = mkdtempSync(resolve('tools/core05b_oracle/.home-r2-'));
const home = join(fixture, 'home');
const profileHome = join(fixture, 'userprofile');
const agentDir = join(fixture, 'selected');
const cwd = join(fixture, 'workspace');
const envHome = process.platform === 'win32' ? profileHome : home;
const saved = { ...process.env };
try {
  for (const dir of [home, profileHome, agentDir, cwd]) mkdirSync(dir);
  for (const key of Object.keys(process.env)) delete process.env[key];
  Object.assign(process.env, {
    HOME: home, USERPROFILE: profileHome, PI_CODING_AGENT_DIR: agentDir,
    PI_PACKAGE_DIR: '~/package', PI_OFFLINE: '1', TEMP: fixture, TMP: fixture,
    APPDATA: join(fixture, 'appdata'), LOCALAPPDATA: join(fixture, 'localappdata'),
  });
  assert.equal(homedir(), envHome); // assert native-map isolation before importing Pi or opening paths
  for (const [base, name] of [[home, 'from-home'], [profileHome, 'from-profile']]) {
    const dir = join(base, '.agents', 'skills', name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, 'SKILL.md'), `---\nname: ${name}\ndescription: synthetic fixture\n---\nfixture\n`);
  }
  const pi = resolve('.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent/dist');
  const load = (file) => import(pathToFileURL(join(pi, file)).href);
  const { DefaultPackageManager } = await load('core/package-manager.js');
  const manager = new DefaultPackageManager({ cwd, agentDir, settingsManager: {
    getGlobalSettings: () => ({}), getProjectSettings: () => ({}), isProjectTrusted: () => false,
  } });
  const resources = await manager.resolve();
  // core/package-manager.js:78-79,1976,2017: HOME || homedir(), not USERPROFILE-first.
  const skills = resources.skills.map((entry) => entry.path);
  assert(skills.some((path) => path.startsWith(join(home, '.agents', 'skills'))));
  assert(!skills.some((path) => path.startsWith(join(profileHome, '.agents', 'skills'))));
  console.log('OK c05b-r2 personal skills use HOME');
  const { getPackageDir } = await load('config.js');
  // config.js:311-315 -> utils/paths.js:69-74: homedir().
  assert.equal(getPackageDir(), join(envHome, 'package'));
  console.log('OK c05b-r2 PI_PACKAGE_DIR tilde uses homedir');
  const { resolveToCwd } = await load('core/tools/path-utils.js');
  // core/tools/path-utils.js:42-43 -> utils/paths.js:69-74: homedir().
  assert.equal(resolveToCwd('~/tool.txt', cwd), join(envHome, 'tool.txt'));
  console.log('OK c05b-r2 tool tilde uses homedir');
  console.log('c05b-r2 home oracle: 3 passed; 0 failed');
} finally {
  for (const key of Object.keys(process.env)) delete process.env[key];
  Object.assign(process.env, saved);
  rmSync(fixture, { recursive: true });
}
