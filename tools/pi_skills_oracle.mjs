// A1F items 1, 2, 11. Run with the installed Pi 0.85.1 and its dependencies:
//   node tools/pi_skills_oracle.mjs <absolute-pi-package-root> [out.json] [yaml-vectors.json]
// No real profile, project, credentials, network request, or model turn is used.
// R5 replay: lead verified Windows ARM64/x64, Node 25.9.0, Pi 0.85.1: rc=0, 17 groups.
// R8 replay: Node 25.9.0/Pi 0.85.1 on macOS, including R6 YAML/freshness/trust vectors.
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, isAbsolute, join, relative, sep, win32 } from "node:path";
import { pathToFileURL } from "node:url";
import { runInNewContext } from "node:vm";
import { createRequire } from "node:module";

const [piRoot, output, yamlOutput] = process.argv.slice(2);
if (!piRoot || !isAbsolute(piRoot)) throw new Error("Pass an absolute installed Pi package root");
assert.equal(JSON.parse(readFileSync(join(piRoot, "package.json"), "utf8")).version, "0.85.1");
const root = mkdtempSync(join(tmpdir(), "pz-a1fs-"));
const home = join(root, "home");
const cwd = join(root, "project");
const agentDir = join(root, "profile");
const put = (rel, bytes) => {
  const path = join(root, rel);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, bytes);
};
const skill = (rel, name, description) => put(rel,
  `---\nname: ${name}\ndescription: ${description}\n---\nBody.\n`);
const stable = (text) => text.replaceAll(root, "<ROOT>").split(sep).join("/");
const rel = (path) => relative(root, path).split(sep).join("/");
// Optional fields must survive JSON serialization, not become a made-up path or
// vanish as undefined. Keep required resource/skill paths strict through rel().
const optionalRel = (path) => path === undefined ? null : rel(path);
const recordResource = (r) => ({ path: rel(r.path), enabled: r.enabled,
  metadata: { ...r.metadata, baseDir: optionalRel(r.metadata.baseDir) } });
// Pi diagnostics use path, not a skill's filePath (skills.js:217,227,331-340).
const recordDiagnostic = (d) => ({ ...d, message: stable(d.message),
  path: optionalRel(d.path), filePath: optionalRel(d.filePath),
  collision: d.collision ? { ...d.collision,
    winnerPath: optionalRel(d.collision.winnerPath), loserPath: optionalRel(d.collision.loserPath) } : null });
const imp = (file) => import(pathToFileURL(join(piRoot, "dist", "core", file)).href);

try {
  for (const dir of [home, cwd, agentDir]) mkdirSync(dir, { recursive: true });
  Object.assign(process.env, {
    HOME: home, USERPROFILE: home, APPDATA: join(home, "AppData", "Roaming"),
    PI_CODING_AGENT_DIR: agentDir, PI_OFFLINE: "1",
  });
  const { SettingsManager } = await imp("settings-manager.js");
  const { DefaultPackageManager } = await imp("package-manager.js");
  const { loadSkills, formatSkillsForPrompt } = await imp("skills.js");
  const { parseFrontmatter } = await imp("../utils/frontmatter.js");
  const report = {
    source: "Pi 0.85.1 installed source; full package resolution plus loadSkills; no bundle imports",
    node: process.versions.node, platform: process.platform,
    order: [], disabledPackages: [], packageResolution: [], driveSpelling: [], overrides: [], defaultTools: [],
    commandIdentity: [], manifestLiterals: [], rankCollisions: [], yamlQuoting: [], promptOrder: [], bodyNormalization: [], parserAudit: [],
    yamlForms: [], invocationFreshness: [], trustedCollisions: [], templateExpansion: [],
    pzDivergences: ["!glob explicitly unsupported", "Truthy non-iterable defaultTools produces WrongType, not Pi TypeError", "Non-string defaultTools array elements remain explicitly refused by pz",
      "UnsupportedSkillYaml explicitly refuses custom/non-core tags, complex/non-string keys, cyclic aliases, compact sequence maps, keep-chomping blocks, ambiguous compact plain keys and unsupported tag coercions",
      "SkillYamlLimitExceeded bounds pz parsing to 4 MiB, 8192 nodes/lines and depth 32",
      "Invocation failures surface typed Zig errors rather than Node's platform-specific OS/YAML error text"],
  };

  // Resolve from Pi, never a separately installed yaml version or a reimplementation.
  const piRequire = createRequire(join(piRoot, "package.json"));
  const { parse: parseYaml } = piRequire("yaml");
  const picked = (fm) => ({ name: fm?.name ?? null, description: fm?.description ?? null,
    disable: fm?.["disable-model-invocation"] ?? null });
  const yamlForms = [
    ["str-tags", "name: !!str demo\ndescription: !!str Useful\ndisable-model-invocation: !!bool true", ["demo", "Useful", true]],
    ["name-only-tag", "name: !!str demo\ndescription: Useful", ["demo", "Useful", null]],
    ["int-tag", "name: !!int 12\ndescription: Useful", [12, "Useful", null]],
    ["float-tag", "name: !!float 1.5\ndescription: Useful", [1.5, "Useful", null]],
    ["null-tag", "name: !!null null\ndescription: Useful", [null, "Useful", null]],
    ["bool-tag", "name: !!bool false\ndescription: Useful", [false, "Useful", null]],
    ["str-coercion", "name: !!str true\ndescription: !!str 123", ["true", "123", null]],
    ["quoted-tags", "name: !!int '12'\ndescription: !!str 'Useful'\ndisable-model-invocation: !!bool 'True'", [12, "Useful", true]],
    ["verbatim-tags", "name: !<tag:yaml.org,2002:str> demo\ndescription: !<tag:yaml.org,2002:str> Useful", ["demo", "Useful", null]],
    ["verbatim-flow-map", "{ name: !<tag:yaml.org,2002:str> demo, description: !<tag:yaml.org,2002:str> Useful }", ["demo", "Useful", null]],
    ["unterminated-verbatim-tag", "name: !<tag:yaml.org,2002:str demo\ndescription: Useful", null, "InvalidYaml"],
    ["unseparated-verbatim-tag", "name: !<tag:yaml.org,2002:str>demo\ndescription: Useful", null, "InvalidYaml"],
    ["anchors-aliases", "label: &n !!str demo\nname: *n\nsummary: !!str &d Useful\ndescription: *d\noff: &t true\ndisable-model-invocation: *t", ["demo", "Useful", true]],
    ["anchor-redefinition", "label: &n wrong\nlabel2: &n demo\nname: *n\ndescription: &d >-\n  Useful\ndisable-model-invocation: true", ["demo", "Useful", true]],
    ["nested-flow-anchors", "meta: {summary: &d Useful, off: &t true}\nname: demo\ndescription: *d\ndisable-model-invocation: *t", ["demo", "Useful", true]],
    ["nested-block-anchors", "meta:\n  summary: &d Useful\n  off: &t true\nname: demo\ndescription: *d\ndisable-model-invocation: *t", ["demo", "Useful", true]],
    ["flow-map", "# comment\n{ name: !!str demo, description: &d \"Useful\", disable-model-invocation: !!bool true }", ["demo", "Useful", true]],
    ["double-flow-scalar", 'name: demo\ndescription: "Use\\\n  ful"', ["demo", "Useful", null]],
    ["single-flow-scalar", "name: demo\ndescription: 'It''s\n  useful'", ["demo", "It's useful", null]],
    ["plain-multiline", "name: demo\ndescription: first\n  second\n\n  third", ["demo", "first second\nthird", null]],
    ["tagged-continuation", "name: !!str\n  true\ndescription: !!str\n  123\ndisable-model-invocation: !!bool 'True'", ["true", "123", true]],
    ["tagged-literal", "name: !!str |-\n  demo\ndescription: &d >-\n  Useful", ["demo", "Useful", null]],
    ["literal-clip", "name: demo\ndescription: !!str |\n  First\n    indented\n  Last\n", ["demo", "First\n  indented\nLast\n", null]],
    ["literal-keep", "name: demo\ndescription: !!str |+\n  First\n    indented\n  Last\n", null, "UnsupportedSkillYaml"],
    ["folded-keep", "name: demo\ndescription: >+\n  Useful\n", null, "UnsupportedSkillYaml"],
    ["folded-strip", "name: demo\ndescription: &d >-\n  First line\n  continues\n\n  Next paragraph", ["demo", "First line continues\nNext paragraph", null]],
    ["invalid-int-cast", "name: !!int --12\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["invalid-bool-cast", "name: !!bool yes\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["invalid-float-cast", "name: !!float NaN\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["custom-tag", "name: !custom demo\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["binary-tag", "name: !!binary ZGVtbw==\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["complex-key", "? [name, other]\n: demo\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["non-string-keys", "01: one\n1: two\nname: demo\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["cyclic-alias", "meta: &cycle [*cycle]\nname: demo\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["compact-sequence-map", "meta:\n  - key: value\nname: demo\ndescription: Useful", null, "UnsupportedSkillYaml"],
    ["compact-plain-key", "{name:demo, description: Useful}", null, "UnsupportedSkillYaml"],
    ["duplicate-key", "name: demo\ndescription: One\ndescription: Two", null, "InvalidYaml"],
    ["raw-control", "name: demo\ndescription: Use\x00ful", null, "InvalidYaml"],
    ["tab-indent", "\tname: demo\ndescription: Useful", null, "InvalidYaml"],
    ["inline-sequence-indicator", "name: - demo\ndescription: Useful", null, "InvalidYaml"],
    ["reserved-scalar-indicator", "name: demo\ndescription: ]Useful", null, "InvalidYaml"],
  ];
  for (const [label, yaml, expected, pzExpectedError] of yamlForms) {
    const content = `---\n${yaml}\n---\nBody.`;
    const file = join(root, "yaml-forms", label, "SKILL.md");
    put(`yaml-forms/${label}/SKILL.md`, content);
    // Load every vector, including invalid YAML, through the real Pi loader.
    // Do not fabricate a loader result from the low-level parser or pz's refusal.
    const loaded = loadSkills({ cwd, agentDir, skillPaths: [file], includeDefaults: false });
    const metadata = loaded.skills.map((s) => ({ name: s.name, description: s.description, disable: s.disableModelInvocation }));
    const diagnostics = loaded.diagnostics.map(recordDiagnostic);
    const warnings = [];
    let fm;
    // Preserve Pi's default object conversion. mapAsMap would change complex-key
    // semantics; the stringify warning is Pi behavior, not a reason to change options.
    try { fm = parseYaml(yaml, { onWarning: (w) => warnings.push(w.message) }); }
    catch (error) {
      if (!pzExpectedError) throw error;
      assert.throws(() => parseFrontmatter(content), { message: error.message }, label);
      assert.deepEqual(metadata, [], label);
      assert.equal(loaded.diagnostics.length, 1, label);
      assert.equal(loaded.diagnostics[0].type, "warning", label);
      assert.equal(loaded.diagnostics[0].path, file, label);
      assert.equal(loaded.diagnostics[0].filePath, undefined, label);
      assert.equal(loaded.diagnostics[0].message, error.message, label);
      report.yamlForms.push({ case: label, yaml, error: error.message, metadata, diagnostics, warnings, pzExpectedError });
      continue;
    }
    const fields = picked(fm);
    if (expected) assert.deepEqual([fields.name, fields.description, fields.disable], expected, label);
    assert.deepEqual(picked(parseFrontmatter(content).frontmatter), fields, label);
    if (expected) {
      const name = typeof fields.name === "string" && fields.name ? fields.name : label;
      assert.deepEqual(metadata, [{ name, description: fields.description, disable: fields.disable === true }], label);
    }
    report.yamlForms.push({ case: label, yaml, fields, metadata, diagnostics, warnings, pzExpectedError: pzExpectedError ?? null });
  }

  // Reproduce resources_test.zig's existing template through Pi's actual function.
  // Bare braced positions are not alternatives in Pi's substitution regex (:58).
  const { substituteArgs } = await imp("prompt-templates.js");
  const template = "${1} ${1:-none} ${@:2} ${@:2:1} ${ARGUMENTS:-none}";
  const templateArgs = ["a", "b", "c"];
  const templateResult = substituteArgs(template, templateArgs);
  assert.equal(templateResult, "${1} a b c b a b c");
  report.templateExpansion.push({ case: "existing-braced-position", template, args: templateArgs, result: templateResult });

  // The actual session method, with no model or real profile/session construction.
  const { AgentSession } = await imp("agent-session.js");
  const freshFile = join(root, "fresh/SKILL.md");
  skill("fresh/SKILL.md", "demo", "Original");
  const registered = loadSkills({ cwd, agentDir, skillPaths: [freshFile], includeDefaults: false }).skills[0];
  assert.equal(registered.name, "demo");
  const events = [];
  const receiver = { resourceLoader: { getSkills: () => ({ skills: [registered] }) },
    _extensionRunner: { emitError: (event) => events.push(event) } };
  const original = "/skill:demo argument";
  put("fresh/SKILL.md", "\uFEFF---\r\nname: renamed\r\ndescription: Changed\r\n---\r\n New body. \r\n");
  const edited = AgentSession.prototype._expandSkillCommand.call(receiver, original);
  assert.equal(edited, `<skill name="demo" location="${freshFile}">\nReferences are relative to ${dirname(freshFile)}.\n\nNew body.\n</skill>\n\nargument`);
  assert.deepEqual(events, []);
  report.invocationFreshness.push({ case: "edit-then-invoke", result: stable(edited), registered: { name: registered.name, description: registered.description } });
  for (const kind of ["delete", "read", "parse"]) {
    rmSync(freshFile, { recursive: true, force: true });
    if (kind === "read") mkdirSync(freshFile);
    if (kind === "parse") put("fresh/SKILL.md", "---\nname: demo\ndescription: One\ndescription: Two\n---\nChanged body");
    events.length = 0;
    const result = AgentSession.prototype._expandSkillCommand.call(receiver, original);
    assert.equal(result, original);
    assert.equal(events.length, 1);
    assert.equal(events[0].extensionPath, freshFile);
    assert.equal(events[0].event, "skill_expansion");
    assert.ok(events[0].error.length > 0);
    if (kind === "delete") assert.ok(events[0].error.includes("ENOENT"));
    if (kind === "read") assert.ok(events[0].error.includes("EISDIR"));
    if (kind === "parse") assert.ok(events[0].error.includes("Map keys must be unique"));
    report.invocationFreshness.push({ case: `${kind}-failure`, result, events: events.map((e) => ({ ...e, extensionPath: stable(e.extensionPath), error: stable(e.error) })) });
  }

  const bodyContent = "\uFEFF---\r\nname: \"demo\"\r\ndescription: 'Demo'\r\n---\r\n\r\nLine one\r\nLine two\r\n";
  const parsedBody = parseFrontmatter(bodyContent);
  assert.deepEqual(parsedBody.frontmatter, { name: "demo", description: "Demo" });
  assert.equal(parsedBody.body, "Line one\nLine two");
  report.bodyNormalization.push({ case: "bom-crlf-frontmatter", content: bodyContent,
    frontmatter: parsedBody.frontmatter, body: parsedBody.body });

  const auditHeader = "---\nname: demo\ndescription: Demo\nuser-invocable: false\n---\n";
  const auditFile = join(root, "parser-audit/SKILL.md");
  function auditParser(label, bytes, expectedBody) {
    put("parser-audit/SKILL.md", bytes);
    const loaded = loadSkills({ cwd, agentDir, skillPaths: [auditFile], includeDefaults: false });
    const metadata = loaded.skills.map((s) => ({ name: s.name, description: s.description,
      disableModelInvocation: s.disableModelInvocation, userInvocable: s.userInvocable ?? null }));
    assert.deepEqual(metadata, [{ name: "demo", description: "Demo", disableModelInvocation: false, userInvocable: null }]);
    const body = parseFrontmatter(readFileSync(auditFile, "utf8")).body;
    assert.equal(body, expectedBody);
    report.parserAudit.push({ case: label, metadata, inputBytes: bytes.length, bodyBytes: Buffer.byteLength(body) });
  }
  auditParser("lossy-utf8-body-native-field-ignored", Buffer.concat([Buffer.from(auditHeader), Buffer.from([0xff])]), "�");
  const aboveNativeBody = "x".repeat(64 * 1024 + 1 - Buffer.byteLength(auditHeader));
  auditParser("above-native-64kib-limit", Buffer.from(auditHeader + aboveNativeBody), aboveNativeBody);

  async function resolveSkills(settings, projectTrusted = false) {
    put("profile/settings.json", JSON.stringify(settings));
    const settingsManager = SettingsManager.create(cwd, agentDir, { projectTrusted });
    const pm = new DefaultPackageManager({ cwd, agentDir, settingsManager });
    const resources = (await pm.resolve()).skills;
    const loaded = loadSkills({ cwd, agentDir, skillPaths: resources.filter((r) => r.enabled).map((r) => r.path), includeDefaults: false });
    return { resources, loaded };
  }

  put("profile/npm/node_modules/demo/package.json", JSON.stringify({
    name: "demo", version: "1.0.0", pi: { skills: ["skills"] },
  }));
  skill("profile/extra/SKILL.md", "same", "Settings wins");
  skill("profile/npm/node_modules/demo/skills/SKILL.md", "same", "Package loses");
  for (const settings of [
    { skills: ["extra"], packages: ["npm:demo"] },
    { packages: ["npm:demo"], skills: ["extra"] },
    { skills: ["npm/node_modules/demo/skills/SKILL.md", "extra/SKILL.md"], packages: ["npm:demo"] },
  ]) {
    const { resources, loaded } = await resolveSkills(settings);
    const summary = loaded.skills.map((s) => ({ name: s.name, description: s.description, path: rel(s.filePath) }));
    assert.deepEqual(summary, [{ name: "same", description: "Settings wins", path: "profile/extra/SKILL.md" }]);
    const collision = loaded.diagnostics.find((d) => d.type === "collision");
    assert.equal(rel(collision.collision.winnerPath), "profile/extra/SKILL.md");
    const prompt = stable(formatSkillsForPrompt(loaded.skills));
    const block = prompt.slice(prompt.indexOf("<available_skills>"));
    assert.equal(block, `<available_skills>\n  <skill>\n    <name>same</name>\n    <description>Settings wins</description>\n    <location><ROOT>/profile/extra/SKILL.md</location>\n  </skill>\n</available_skills>`);
    report.order.push({ keys: Object.keys(settings), resources: resources.map((r) => ({ path: rel(r.path), enabled: r.enabled })), summary, block });
  }

  const packageFile = join(agentDir, "npm/node_modules/demo/skills/SKILL.md");
  for (const settings of [
    { packages: [{ source: "npm:demo", skills: [] }], skills: ["npm/node_modules/demo/skills/SKILL.md"] },
    { skills: ["npm/node_modules/demo/skills", "+npm/node_modules/demo/skills"], packages: [{ source: "npm:demo", skills: [] }] },
  ]) {
    const { resources, loaded } = await resolveSkills(settings);
    const owner = resources.find((r) => r.path === packageFile);
    assert.ok(owner);
    assert.equal(owner.enabled, false);
    assert.equal(owner.metadata.origin, "package");
    assert.deepEqual(loaded.skills, []);
    assert.deepEqual(loaded.diagnostics, []);
    const cli = loadSkills({ cwd, agentDir, includeDefaults: false,
      skillPaths: [...resources.filter((r) => r.enabled).map((r) => r.path), packageFile],
    });
    assert.deepEqual(cli.skills.map((s) => s.name), ["same"]);
    report.disabledPackages.push({ settings, path: rel(owner.path), enabled: owner.enabled,
      owner: owner.metadata.origin, names: [], withExplicitCli: ["same"] });
  }
  rmSync(packageFile);
  skill("profile/npm/node_modules/demo/skills/keep/SKILL.md", "keep", "Keep");
  skill("profile/npm/node_modules/demo/skills/drop/SKILL.md", "drop", "Drop");
  for (const selected of ["skills/keep/SKILL.md", "skills/keep"]) {
    const settings = { packages: [{ source: "npm:demo", skills: [selected] }], skills: ["npm/node_modules/demo/skills"] };
    const { resources, loaded } = await resolveSkills(settings);
    assert.deepEqual(loaded.skills.map((s) => s.name), ["keep"]);
    assert.deepEqual(loaded.diagnostics, []);
    const disabled = resources.find((r) => r.path.endsWith(`${sep}drop${sep}SKILL.md`));
    assert.ok(disabled);
    assert.equal(disabled.enabled, false);
    assert.equal(disabled.metadata.origin, "package");
    report.disabledPackages.push({ settings, disabled: rel(disabled.path), names: ["keep"] });
  }

  const packageManifest = (pi) => put("profile/npm/node_modules/demo/package.json",
    JSON.stringify({ name: "demo", version: "1.0.0", ...(pi === undefined ? {} : { pi }) }));
  skill("profile/npm/node_modules/demo/a/SKILL.md", "same", "A");
  skill("profile/npm/node_modules/demo/b/SKILL.md", "same", "B");
  packageManifest({ skills: ["a/SKILL.md", "b/SKILL.md"] });
  for (const selected of [["b/SKILL.md", "a/SKILL.md"], ["a/SKILL.md", "b/SKILL.md"]]) {
    const { resources, loaded } = await resolveSkills({ packages: [{ source: "npm:demo", skills: selected }] });
    assert.deepEqual(loaded.skills.map((s) => s.description), ["A"]);
    assert.equal(rel(loaded.diagnostics[0].collision.winnerPath), "profile/npm/node_modules/demo/a/SKILL.md");
    assert.deepEqual(resources.map((r) => rel(r.path)), ["profile/npm/node_modules/demo/a/SKILL.md", "profile/npm/node_modules/demo/b/SKILL.md"]);
    report.packageResolution.push({ case: "filter-order", selected, winner: "A" });
  }
  for (const [entries, selected, winner, diagnostics] of [
    [["a", "b"], ["b", "+a"], "A", 1],
    [["a", "b"], ["SKILL.md", "-b"], "A", 0],
    [["a", "b"], ["b"], "B", 0],
    [["a", "b"], ["SKILL.md", "-a", "+a"], "B", 0],
    [["a", "b", "+a", "-a"], ["+a", "+missing"], "B", 0],
    [["a", "a", "b"], ["missing"], "", 0],
  ]) {
    packageManifest({ skills: entries });
    const { loaded } = await resolveSkills({ packages: [{ source: "npm:demo", skills: selected }] });
    assert.deepEqual(loaded.skills.map((s) => s.description), winner ? [winner] : []);
    assert.equal(loaded.diagnostics.length, diagnostics);
    report.packageResolution.push({ case: "pattern-phases", entries, selected, winner, diagnostics });
  }
  for (const [entries, selected, winner] of [
    [["a", "b", "!a", "+a"], ["SKILL.md"], "B"],
    [["[ab]/SKILL.md", "a*/SKILL.md"], ["SKILL.md"], "A"],
    [["a", "b"], ["!a"], "B"],
    [["a", "b"], ["@(a|b)"], "A"],
    [["a", "b"], ["#a"], ""],
    [["a", "b"], ["[ab]"], "A"],
  ]) {
    packageManifest({ skills: entries });
    const { loaded } = await resolveSkills({ packages: [{ source: "npm:demo", skills: selected }] });
    assert.deepEqual(loaded.skills.map((s) => s.description), winner ? [winner] : []);
    report.packageResolution.push({ case: "unsupported-pattern-boundary", entries, selected, winner,
      pzExpectedError: "UnsupportedPackageSkillPattern" });
  }
  for (const pi of [undefined, {}, { skills: [] }]) {
    packageManifest(pi);
    const { resources, loaded } = await resolveSkills({ packages: [{ source: "npm:demo", skills: [] }], skills: ["npm/node_modules/demo/skills"] });
    assert.deepEqual(loaded.skills, []);
    assert.deepEqual(loaded.diagnostics, []);
    const owned = resources.filter((r) => r.metadata.origin === "package");
    assert.equal(owned.length, 2);
    assert.ok(owned.every((r) => !r.enabled));
    report.packageResolution.push({ case: "convention-filtered", pi: pi ?? null, owned: owned.map((r) => rel(r.path)), names: [] });
  }
  for (const [pi, spec, expected] of [
    [undefined, "npm:demo", ["drop", "keep"]],
    [{}, "npm:demo", []],
    [{ skills: [] }, "npm:demo", []],
    [{}, { source: "npm:demo" }, ["drop", "keep"]],
    [{ skills: [] }, { source: "npm:demo" }, []],
  ]) {
    packageManifest(pi);
    const { loaded } = await resolveSkills({ packages: [spec] });
    assert.deepEqual(loaded.skills.map((s) => s.name).sort(), expected);
    assert.deepEqual(loaded.diagnostics, []);
    report.packageResolution.push({ case: "unfiltered-convention", pi: pi ?? null, spec, names: expected });
  }
  packageManifest({ skills: ["skills", "-skills/drop"] });
  const excluded = await resolveSkills({ packages: [{ source: "npm:demo", skills: [] }], skills: ["npm/node_modules/demo/skills/drop/SKILL.md"] });
  assert.deepEqual(excluded.loaded.skills.map((s) => s.name), ["drop"]);
  assert.deepEqual(excluded.loaded.diagnostics, []);
  const drop = excluded.resources.find((r) => r.path.endsWith(`${sep}drop${sep}SKILL.md`));
  assert.ok(drop?.enabled);
  assert.equal(drop.metadata.origin, "top-level");
  report.packageResolution.push({ case: "manifest-exclusion-not-owned", names: ["drop"], owner: drop.metadata.origin });
  packageManifest({ skills: ["skills"] });

  // Execute the pinned Pi exact-stage functions, not a rewritten matcher. Read
  // contract source only from .parity-notes/pi, never from dist/bundle.
  // Node's win32 paths cover drive spelling without claiming Windows filesystem replay.
  const pmSource = readFileSync(new URL("../.parity-notes/pi/pi-coding-agent/dist/core/package-manager.js", import.meta.url), "utf8");
  function sourceBetween(start, end) {
    const from = pmSource.indexOf(start);
    const to = pmSource.indexOf(end, from);
    assert.ok(from >= 0 && to > from, `Pi source boundary missing: ${start}`);
    return pmSource.slice(from, to);
  }
  const exact = runInNewContext(
    sourceBetween("function toPosixPath(p) {", "function getHomeDir() {") +
    sourceBetween("function normalizeExactPattern(pattern) {", "function applyPatterns(allPaths, patterns, baseDir) {") +
    "\nisEnabledByOverrides", { sep: win32.sep, relative: win32.relative, basename: win32.basename, dirname: win32.dirname },
  );
  const lowerCandidate = win32.resolve("c:\\Agent", "skills/demo/SKILL.md");
  assert.equal(lowerCandidate, "c:\\Agent\\skills\\demo\\SKILL.md");
  for (const [candidate, pattern, enabled] of [
    [lowerCandidate, "-c:/Agent/skills/demo/SKILL.md", false],
    [lowerCandidate, "-C:/Agent/skills/demo/SKILL.md", true],
    [win32.resolve("c:\\Agent", "C:/Agent/skills/demo/SKILL.md"), "-c:/Agent/skills/demo/SKILL.md", true],
  ]) {
    assert.equal(exact(candidate, [pattern], "c:\\Agent"), enabled);
    report.driveSpelling.push({ candidate, pattern, enabled,
      oracle: "installed Pi exact-stage source with Node win32 paths; Windows filesystem still pending" });
  }

  skill("profile/extra/SKILL.md", "extra", "Extra");
  skill("profile/skills/demo/SKILL.md", "demo", "Demo");
  skill("profile/skills/nested/deep/SKILL.md", "deep", "Deep");
  skill("home/.agents/skills/user/SKILL.md", "user", "User");
  const all = ["deep", "demo", "user"];
  const withoutDemo = ["deep", "user"];
  const cases = [
    ...["-skills/demo", "-skills/demo/SKILL.md", "-./skills/demo", "-.\\skills/demo",
      `-${join(agentDir, "skills", "demo")}`, `-${join(agentDir, "skills", "demo", "SKILL.md")}`,
    ].map((p) => [[p], withoutDemo]),
    [["-skills/user"], ["deep", "demo"]],
    [["+skills/demo", "+extra", "+missing"], all],
    [["+skills/demo", "-skills/demo"], withoutDemo],
    [["-skills/demo", "+skills/demo"], withoutDemo],
    [["extra", "+extra", "-extra"], all],
    ...["-demo", "-SKILL.md", "-skills", "-skills/demo/", "-skills/./demo", "-skills/DEMO", "-skills/demo/skill.md", "-././skills/demo", "-skills/de*", "-skills/[d]emo"].map((p) => [[p], all]),
    // Pi's force-include re-enables a glob-disabled skill; pz deliberately refuses !glob.
    [["!skills/demo", "+skills/demo"], all],
    [["!skills/demo", "+skills/demo", "-skills/demo"], withoutDemo],
  ];
  if (process.platform === "win32") {
    cases.push([["-.\\skills\\demo"], withoutDemo], [["-skills\\DEMO"], all]);
  }
  for (const [entries, expected] of cases) {
    const { loaded } = await resolveSkills({ skills: entries });
    const names = loaded.skills.map((s) => s.name).sort();
    assert.deepEqual(names, expected, JSON.stringify(entries));
    assert.deepEqual(loaded.diagnostics, [], JSON.stringify(entries));
    report.overrides.push({ entries: entries.map(stable), names });
  }

  skill("profile/skills/loose.md", "loose", "Loose");
  skill("profile/extra/one.md", "one", "One");
  for (const [entries, expected] of [
    [["extra/one.md", "-skills"], ["deep", "demo", "loose", "one", "user"]],
    [["extra/one.md", "-extra/one.md"], ["deep", "demo", "loose", "user"]],
    [["extra/one.md", "-skills/loose.md"], ["deep", "demo", "one", "user"]],
  ]) {
    const { loaded } = await resolveSkills({ skills: entries });
    assert.deepEqual(loaded.skills.map((s) => s.name).sort(), expected);
    assert.deepEqual(loaded.diagnostics, []);
    report.overrides.push({ entries, names: expected });
  }
  rmSync(join(agentDir, "skills", "loose.md"));
  const aliasEntries = ["../home/.agents/skills", "-../home/.agents/skills/user"];
  const alias = await resolveSkills({ skills: aliasEntries });
  assert.deepEqual(alias.loaded.skills.map((s) => s.name).sort(), ["deep", "demo"]);
  const cli = loadSkills({ cwd, agentDir, includeDefaults: false,
    skillPaths: [...alias.resources.filter((r) => r.enabled).map((r) => r.path), join(home, ".agents/skills/user/SKILL.md")],
  });
  assert.deepEqual(cli.skills.map((s) => s.name).sort(), all);
  report.overrides.push({ entries: aliasEntries, names: ["deep", "demo"], withExplicitCli: all });

  put("project/.git/HEAD", "ref: refs/heads/main\n");
  skill("project/.pi/skills/local/SKILL.md", "local", "Local");
  skill("profile/npm/node_modules/demo/skills/SKILL.md", "package", "Package");
  const scopedEntries = ["-npm/node_modules/demo/skills", "-../project/.pi/skills/local"];
  const scoped = await resolveSkills({ skills: scopedEntries, packages: ["npm:demo"] }, true);
  const scopedNames = scoped.loaded.skills.map((s) => s.name).sort();
  assert.deepEqual(scopedNames, ["deep", "demo", "local", "package", "user"]);
  assert.deepEqual(scoped.loaded.diagnostics, []);
  report.overrides.push({ entries: scopedEntries, names: scopedNames, projectTrusted: true });

  // Execute the real SDK selection too, not just an approximation of [...tools].
  const { createAgentSession } = await imp("sdk.js");
  const { SessionManager } = await imp("session-manager.js");
  const { DefaultResourceLoader } = await imp("resource-loader.js");
  const model = {
    api: "openai-completions", provider: "oracle", id: "oracle", name: "oracle",
    reasoning: false, input: ["text"], contextWindow: 8192, maxTokens: 1024,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
  };
  const defaults = ["read", "bash", "edit", "write"];
  const values = ["read", "r🐈é", "", 7, -1, 1.5, {}, true, ["", "read"], [""], 0, 0.0, -0, -0.0, null, false, [], ["read", 3]];
  for (const value of values) {
    // Exercise actual file-load validation/migration, not merely inMemory construction.
    put("profile/settings.json", JSON.stringify({ defaultTools: value }));
    const settingsManager = SettingsManager.create(cwd, agentDir, { projectTrusted: false });
    const nonIterable = (typeof value === "number" && value !== 0) || value === true ||
      (value !== null && !Array.isArray(value) && typeof value === "object");
    if (nonIterable) {
      assert.throws(() => settingsManager.getDefaultTools(), { name: "TypeError" });
      report.defaultTools.push({ value, getterError: "TypeError" });
      // sdk.js:140 calls the getter unconditionally, even with explicit tools/noTools.
      continue;
    }
    const configured = settingsManager.getDefaultTools();
    const resourceLoader = new DefaultResourceLoader({ cwd, agentDir, settingsManager, noExtensions: true, noSkills: true, noPromptTemplates: true });
    await resourceLoader.reload();
    const { session } = await createAgentSession({
      cwd, agentDir, model, settingsManager, resourceLoader,
      sessionManager: SessionManager.inMemory(cwd),
    });
    try {
      const expectedConfigured = typeof value === "string" ? (value ? [...value] : undefined) :
        (Array.isArray(value) ? value : undefined);
      assert.deepEqual(configured, expectedConfigured);
      const expectedActive = (configured ?? defaults).filter((name) => defaults.includes(name));
      assert.deepEqual(session.getActiveToolNames(), expectedActive);
      report.defaultTools.push({ value, configured: configured ?? null, active: session.getActiveToolNames() });
    } finally {
      await session.dispose();
    }
  }
  // R1/R2: isolate these fixtures from the earlier automatic home/profile skills.
  const commandHome = join(root, "commands/home");
  const commandCwd = join(root, "commands/project");
  const commandDir = join(root, "commands/profile");
  for (const dir of [commandHome, commandCwd, commandDir]) mkdirSync(dir, { recursive: true });
  const oldHome = { HOME: process.env.HOME, USERPROFILE: process.env.USERPROFILE };
  Object.assign(process.env, { HOME: commandHome, USERPROFILE: commandHome });
  try {
    const commandManifest = (name, entries) => put(`commands/profile/npm/node_modules/${name}/package.json`,
      JSON.stringify({ name, version: "1.0.0", pi: { skills: entries } }));
    async function commandSkills(settings, projectTrusted = false) {
      put("commands/profile/settings.json", JSON.stringify(settings));
      const settingsManager = SettingsManager.create(commandCwd, commandDir, { projectTrusted });
      const pm = new DefaultPackageManager({ cwd: commandCwd, agentDir: commandDir, settingsManager });
      const resources = (await pm.resolve()).skills;
      const loaded = loadSkills({ cwd: commandCwd, agentDir: commandDir,
        skillPaths: resources.filter((r) => r.enabled).map((r) => r.path), includeDefaults: false });
      return { ...loaded, resources };
    }
    const summary = (loaded) => loaded.skills.map((s) => `${s.name}:${s.description}`);
    function assertPromptOrder(label, loaded) {
      const prompt = stable(formatSkillsForPrompt(loaded.skills));
      assert.ok(prompt.includes("<available_skills>"), label);
      const block = prompt.slice(prompt.indexOf("<available_skills>"));
      const names = [...block.matchAll(/    <name>(.*?)<\/name>/g)].map((m) => m[1]);
      const paths = [...block.matchAll(/    <location>(.*?)<\/location>/g)].map((m) => m[1]);
      assert.deepEqual(names, loaded.skills.map((s) => s.name), `${label}: prompt name order`);
      assert.deepEqual(paths, loaded.skills.map((s) => stable(s.filePath)), `${label}: prompt location order`);
      report.promptOrder.push({ case: label, names, block });
    }
    function assertCollision(loaded, winner, loser) {
      const collisions = loaded.diagnostics.filter((d) => d.type === "collision");
      assert.equal(collisions.length, 1);
      const diagnostic = collisions[0];
      assert.equal(diagnostic.path, diagnostic.collision.loserPath);
      assert.equal(diagnostic.filePath, undefined);
      assert.equal(rel(diagnostic.collision.winnerPath), winner);
      assert.equal(rel(diagnostic.collision.loserPath), loser);
      return { winner: rel(diagnostic.collision.winnerPath), loser: rel(diagnostic.collision.loserPath) };
    }
    commandManifest("demo", ["skills/a/SKILL.md", "skills/b/SKILL.md"]);
    skill("commands/profile/npm/node_modules/demo/skills/a/SKILL.md", "a", "A");
    skill("commands/profile/npm/node_modules/demo/skills/b/SKILL.md", "b", "B");
    const two = await commandSkills({ packages: ["npm:demo"] });
    assert.deepEqual(summary(two), ["a:A", "b:B"]);
    assertPromptOrder("two-enabled-markers", two);
    report.commandIdentity.push({ case: "two-enabled-markers", skills: summary(two) });

    commandManifest("demo", ["slot/SKILL.md", "first/SKILL.md"]);
    commandManifest("other", ["slot/SKILL.md", "last/SKILL.md"]);
    skill("commands/profile/npm/node_modules/demo/slot/SKILL.md", "demo-name", "Demo");
    skill("commands/profile/npm/node_modules/demo/first/SKILL.md", "shared", "First");
    skill("commands/profile/npm/node_modules/other/slot/SKILL.md", "other-name", "Other");
    skill("commands/profile/npm/node_modules/other/last/SKILL.md", "shared", "Last");
    skill("commands/profile/extra/slot/SKILL.md", "settings-name", "Settings");
    skill("commands/profile/skills/slot/SKILL.md", "auto-name", "Auto");
    skill("commands/profile/loose.md", "loose-name", "Loose");
    put("commands/profile/extra/unnamed/SKILL.md", "---\ndescription: Unnamed\n---\nBody.\n");
    const mixed = await commandSkills({ packages: ["npm:demo", "npm:other"],
      skills: ["extra/slot/SKILL.md", "extra/unnamed/SKILL.md", "loose.md"] });
    assert.deepEqual(summary(mixed), ["settings-name:Settings", "unnamed:Unnamed", "loose-name:Loose",
      "auto-name:Auto", "demo-name:Demo", "shared:First", "other-name:Other"]);
    const mixedCollision = assertCollision(mixed, "commands/profile/npm/node_modules/demo/first/SKILL.md",
      "commands/profile/npm/node_modules/other/last/SKILL.md");
    assertPromptOrder("mixed-multiple-packages", mixed);
    report.commandIdentity.push({ case: "mixed-multiple-packages", skills: summary(mixed), ...mixedCollision });

    commandManifest("demo", ["a\\b/SKILL.md"]);
    // Pi package-manager.js:1918-1919 resolves a non-glob entry with native resolve().
    // On POSIX a backslash is literal, not a separator. pz deliberately refuses it.
    skill("commands/profile/npm/node_modules/demo/a/b/SKILL.md", "nested", "Nested");
    if (sep === "/") skill("commands/profile/npm/node_modules/demo/a\\b/SKILL.md", "literal", "Literal");
    const literal = await commandSkills({ packages: ["npm:demo"] });
    // The preceding mixed fixture's settings/auto files still auto-contribute only auto-name.
    assert.deepEqual(summary(literal), sep === "/" ? ["auto-name:Auto", "literal:Literal"] : ["auto-name:Auto", "nested:Nested"]);
    assertPromptOrder("native-backslash-literal", literal);
    report.manifestLiterals.push({ case: "native-backslash-literal", skills: summary(literal),
      ...(sep === "/" ? { pzExpectedError: "UnsupportedPackageSkillPattern" } : {}) });
    report.pzDivergences.push("POSIX package manifest backslash literals explicitly refused with UnsupportedPackageSkillPattern");

    // R5: only direct manifest/settings files; each automatic fixture has one marker.
    // No collision winner or within-rank order depends on directory enumeration.
    rmSync(join(commandDir, "skills/slot/SKILL.md"));
    for (const [source, entry, name, winnerDescription, loserDescription] of [
      ["settings", "extra/rank-settings/SKILL.md", "rank-settings", "Settings rank 2 wins", "Package rank 4 loses to settings"],
      ["auto", "skills/rank-auto/SKILL.md", "rank-auto", "Auto rank 3 wins", "Package rank 4 loses to auto"],
    ]) {
      const packageEntry = `rank-${source}/SKILL.md`;
      const winner = `commands/profile/${entry}`;
      const loser = `commands/profile/npm/node_modules/demo/${packageEntry}`;
      commandManifest("demo", [packageEntry]);
      skill(winner, name, winnerDescription);
      skill(loser, name, loserDescription);
      const settings = { packages: ["npm:demo"], ...(source === "settings" ? { skills: [entry] } : {}) };
      const loaded = await commandSkills(settings);
      assert.deepEqual(summary(loaded), [`${name}:${winnerDescription}`]);
      assert.deepEqual(loaded.resources.map((r) => ({ path: rel(r.path), enabled: r.enabled })),
        [{ path: winner, enabled: true }, { path: loser, enabled: true }]);
      const collision = assertCollision(loaded, winner, loser);
      assertPromptOrder(`${source}-vs-package`, loaded);
      report.rankCollisions.push({ case: `${source}-vs-package`, settings,
        contenders: [{ path: winner, name, description: winnerDescription }, { path: loser, name, description: loserDescription }],
        resources: loaded.resources.map((r) => ({ path: rel(r.path), enabled: r.enabled, origin: r.metadata.origin })),
        skills: summary(loaded), ...collision });
      if (source === "auto") rmSync(join(root, winner));
    }

    // Non-lexical direct settings order pins both YAML scalar decoding and order.
    const quotedFiles = [
      { path: "quotes/z-double-name/SKILL.md", name: '"z-double-name"', description: String.raw`"Double quoted: \"value\""`,
        expected: { name: "z-double-name", description: 'Double quoted: "value"' } },
      { path: "quotes/a-single-name/SKILL.md", name: "'a-single-name'", description: String.raw`'Single quoted: it''s literal \n'`,
        expected: { name: "a-single-name", description: String.raw`Single quoted: it's literal \n` } },
      { path: "quotes/m-plain-name/SKILL.md", name: "m-plain-name # ignored name comment", description: "Plain words # ignored description comment",
        expected: { name: "m-plain-name", description: "Plain words" } },
    ];
    for (const file of quotedFiles) skill(`commands/profile/${file.path}`, file.name, file.description);
    const quotedSettings = { skills: quotedFiles.map((file) => file.path) };
    const quoted = await commandSkills(quotedSettings);
    assert.deepEqual(quoted.skills.map((s) => ({ name: s.name, description: s.description })), quotedFiles.map((file) => file.expected));
    assert.deepEqual(quoted.diagnostics, []);
    assertPromptOrder("double-single-unquoted-scalars", quoted);
    report.yamlQuoting.push({ case: "double-single-unquoted-scalars", settings: quotedSettings, files: quotedFiles, skills: summary(quoted) });

    for (const [label, firstName, firstDescription, lastName, lastDescription, winnerDescription] of [
      ["double-quoted-before-unquoted", '"quoted-shared"', '"Double quoted first"', "quoted-shared", "Unquoted later", "Double quoted first"],
      ["unquoted-before-single-quoted", "quoted-shared", "Unquoted first", "'quoted-shared'", "'Single quoted later'", "Unquoted first"],
    ]) {
      const first = "quotes/z-first/quoted-shared/SKILL.md";
      const last = "quotes/a-later/quoted-shared/SKILL.md";
      skill(`commands/profile/${first}`, firstName, firstDescription);
      skill(`commands/profile/${last}`, lastName, lastDescription);
      const settings = { skills: [first, last] };
      const loaded = await commandSkills(settings);
      assert.deepEqual(summary(loaded), [`quoted-shared:${winnerDescription}`]);
      const collision = assertCollision(loaded, `commands/profile/${first}`, `commands/profile/${last}`);
      assertPromptOrder(label, loaded);
      report.yamlQuoting.push({ case: label, settings,
        files: [{ path: first, name: firstName, description: firstDescription }, { path: last, name: lastName, description: lastDescription }],
        skills: summary(loaded), ...collision });
    }

    // SC01: explicit CLI paths follow the retained selected resources in Pi.
    const selectedFile = "commands/profile/selected/cli-shared/SKILL.md";
    const explicitCliFile = "commands/cli/cli-shared/SKILL.md";
    skill(selectedFile, "cli-shared", "Selected winner");
    skill(explicitCliFile, "cli-shared", "Explicit CLI loses");
    const cliSettings = { skills: ["selected/cli-shared/SKILL.md"] };
    const selectedWinner = await commandSkills(cliSettings);
    assert.deepEqual(summary(selectedWinner), ["cli-shared:Selected winner"]);
    const cliSkillPaths = [...selectedWinner.resources.filter((r) => r.enabled).map((r) => r.path),
      join(root, explicitCliFile)];
    const selectedWithCli = loadSkills({ cwd: commandCwd, agentDir: commandDir,
      skillPaths: cliSkillPaths, includeDefaults: false });
    assert.deepEqual(summary(selectedWithCli), ["cli-shared:Selected winner"]);
    const cliCollision = assertCollision(selectedWithCli, selectedFile, explicitCliFile);
    assertPromptOrder("selected-before-explicit-cli", selectedWithCli);
    report.commandIdentity.push({ case: "selected-before-explicit-cli", settings: cliSettings,
      skillPaths: cliSkillPaths.map(rel),
      contenders: [{ path: selectedFile, description: "Selected winner" }, { path: explicitCliFile, description: "Explicit CLI loses" }],
      skills: summary(selectedWithCli), ...cliCollision });

    // R6/R8 replay: project auto rank 1 beats user settings rank 2 only when trusted
    // (package-manager.js:54-65,1977-1992,2077).
    const projectSkill = "commands/project/.pi/skills/SKILL.md";
    const userSkill = "commands/profile/skills/trust/SKILL.md";
    put("commands/project/.git/HEAD", "ref: refs/heads/main\n");
    skill(projectSkill, "demo", "Project winner");
    skill(userSkill, "demo", "User loser");
    for (const trusted of [false, true]) {
      const loaded = await commandSkills({ skills: ["skills/trust/SKILL.md"] }, trusted);
      assert.deepEqual(summary(loaded), [trusted ? "demo:Project winner" : "demo:User loser"]);
      assert.equal(loaded.diagnostics.filter((d) => d.type === "collision").length, trusted ? 1 : 0);
      const collision = trusted ? assertCollision(loaded, projectSkill, userSkill) : {};
      assertPromptOrder(trusted ? "trusted-project-winner" : "untrusted-project-ignored", loaded);
      // resolve():718-727 passes local settings metadata without baseDir;
      // addAutoDiscoveredResources():1940-1950 includes it for automatic skills.
      const resources = loaded.resources.map(recordResource);
      const user = resources.find((r) => r.path === userSkill);
      assert.ok(user);
      assert.equal(user.metadata.source, "local");
      assert.equal(user.metadata.baseDir, null);
      const rawUser = loaded.resources.find((r) => r.path === join(root, userSkill));
      assert.ok(rawUser);
      assert.equal(Object.hasOwn(rawUser.metadata, "baseDir"), false);
      if (trusted) {
        const project = resources.find((r) => r.path === projectSkill);
        assert.ok(project);
        assert.equal(project.metadata.source, "auto");
        assert.equal(project.metadata.baseDir, "commands/project/.pi");
      }
      report.trustedCollisions.push({ case: trusted ? "trusted-project-winner" : "untrusted-project-ignored",
        skills: summary(loaded), resources, diagnostics: loaded.diagnostics.map(recordDiagnostic), ...collision });
    }
  } finally {
    for (const [key, value] of Object.entries(oldHome)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
  const json = JSON.stringify(report, null, 2) + "\n";
  if (output) writeFileSync(output, json);
  else process.stdout.write(json);
  if (yamlOutput) {
    // Portable parser fixture: keep real Pi fields and explicit pz refusals, not
    // platform-specific diagnostics/paths. Zig pins both these bytes and the count.
    const vectors = report.yamlForms.map(({ case: label, yaml, fields, pzExpectedError }) =>
      ({ case: label, yaml, fields, pzExpectedError }));
    writeFileSync(yamlOutput, JSON.stringify({ source: report.source, node: report.node, vectors }, null, 2) + "\n");
  }
  const groups = Object.entries(report).filter(([key, value]) => key !== "pzDivergences" && Array.isArray(value));
  process.stderr.write(`Pi 0.85.1 / Node ${report.node}: ${groups.map(([key, value]) => `${key}=${value.length}`).join(", ")}\n`);
} finally {
  // Only the unique synthetic directory created above is removed.
  rmSync(root, { recursive: true, force: true });
}
