// Oracle for the Pi 1.4.0 `diffSystemPromptSections`. Runs the shipped
// .pi-ref/1.4.0/pi-coding-agent/dist/core/system-prompt.js and prints the reference JSON
// that src/core/pi_prompt_diff_140.json pins.
//
// Usage: node tools/pi_prompt_diff_oracle.mjs > src/core/pi_prompt_diff_140.json
//
// Every case is a pair of builder inputs: `previous` is the prompt the model already has
// (null: it has no system message yet, so `getCurrentSystemMessage(messages)?.sections`
// is undefined), `current` is the prompt it should have. The patch is what
// `diffSystemPromptSections(previousSections, currentSections)` returns: `undefined` when
// the two agree (printed as a null patch), a section name with its new text when it
// changed, and a null value when the section is gone.
//
// Resolution stubs (module loader hook below); nothing the builder computes is stubbed:
//   "@earendil-works/pi-ai"  -> pi-ai/dist/utils/text.js (the real getSystemMessageText)
//   "../config.js"           -> only getReadmePath/getDocsPath/getExamplesPath (fixed
//                               package dir /pi) plus CONFIG_DIR_NAME/getAgentDir, which
//                               skills.js imports for its loaders, unused by formatSkillsForPrompt
//   "ignore", "yaml", "cross-spawn" -> inert factories, used only by skill file loading and
//                               frontmatter parsing, never by the prompt builder or
//                               formatSkillsForPrompt
//   "../utils/frontmatter.js", "../utils/paths.js", "./source-info.js" -> inert stand-ins
//                               for the same skill loading helpers; the builder and
//                               formatSkillsForPrompt never call them
import { register } from "node:module";
import { fileURLToPath, pathToFileURL } from "node:url";
import path from "node:path";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", ".pi-ref", "1.4.0");
const hooks = `
const root = ${JSON.stringify(pathToFileURL(root).href + "/")};
const stubs = {
  "@earendil-works/pi-ai": root + "pi-ai/dist/utils/text.js",
  "ignore": "data:text/javascript,export default function ignore(){return {add(){},ignores(){return false}}}",
  "cross-spawn": "data:text/javascript,export default function spawn(){throw new Error('cross-spawn stub')};export const sync=spawn",
  "yaml": "data:text/javascript,export function parse(){throw new Error('yaml stub')}",
};
const config = "data:text/javascript," + encodeURIComponent(
  'export const CONFIG_DIR_NAME=".pi";export const getAgentDir=()=>"/pi-agent";' +
  'export const getReadmePath=()=>"/pi/README.md";export const getDocsPath=()=>"/pi/docs";' +
  'export const getExamplesPath=()=>"/pi/examples";');
const frontmatter = "data:text/javascript," + encodeURIComponent(
  'export const parseFrontmatter=()=>({frontmatter:{},body:""});export const stripFrontmatter=(c)=>c;');
const paths = "data:text/javascript," + encodeURIComponent(
  'export const canonicalizePath=(p)=>p;export const resolvePath=(p)=>p;');
const sourceInfo = "data:text/javascript," + encodeURIComponent(
  'export const createSyntheticSourceInfo=(p,o)=>({path:p,source:o.source,scope:o.scope??"temporary",origin:o.origin??"top-level",baseDir:o.baseDir});');
export async function resolve(specifier, context, next) {
  if (stubs[specifier]) return { url: stubs[specifier], shortCircuit: true };
  if (specifier === "../config.js" && context.parentURL?.endsWith("/core/system-prompt.js")) return { url: config, shortCircuit: true };
  if (specifier === "../config.js" && context.parentURL?.endsWith("/core/skills.js")) return { url: config, shortCircuit: true };
  if (specifier === "../utils/frontmatter.js") return { url: frontmatter, shortCircuit: true };
  if (specifier === "../utils/paths.js") return { url: paths, shortCircuit: true };
  if (specifier === "./source-info.js") return { url: sourceInfo, shortCircuit: true };
  return next(specifier, context);
}
`;
register("data:text/javascript," + encodeURIComponent(hooks));

const core = pathToFileURL(path.join(root, "pi-coding-agent/dist/core/system-prompt.js")).href;
const { buildSystemPromptSections, diffSystemPromptSections } = await import(core);

const skills = [
  { name: "alpha", description: "Does <alpha> & more", filePath: "/s/alpha/SKILL.md", disableModelInvocation: false },
  { name: "hidden", description: "Never listed", filePath: "/s/hidden/SKILL.md", disableModelInvocation: true },
  { name: "beta", description: "It's \"beta\"", filePath: "/s/beta/SKILL.md" },
];
const snip = {
  read: "Read file contents",
  bash: "Execute bash commands (ls, grep, find, etc.)",
  edit: "Make precise file edits with exact text replacement",
  write: "Create or overwrite files",
  grep: "Search file contents",
};
const ctx = [
  { path: "/p/AGENTS.md", content: "Be <nice> & \"kind\"\n" },
  { path: "C:\\p\\CLAUDE.md", content: "second" },
];

const cases = [
  // Nothing changed: Pi returns undefined, so there is no patch at all.
  { name: "unchanged", previous: { cwd: "/w", toolSnippets: snip }, current: { cwd: "/w", toolSnippets: snip } },
  // The model has no system message yet: every desired section is new.
  { name: "no_previous", previous: null, current: { cwd: "/w", toolSnippets: snip } },
  // A different tool set changes the tools and the rules, and nothing else.
  {
    name: "tools_changed",
    previous: { cwd: "/w", selectedTools: ["read", "bash"], toolSnippets: snip },
    current: { cwd: "/w", selectedTools: ["read", "bash", "grep"], toolSnippets: snip },
  },
  // The project context is gone: the section is reported as removed.
  {
    name: "section_removed",
    previous: { cwd: "/w", toolSnippets: snip, contextFiles: ctx },
    current: { cwd: "/w", toolSnippets: snip },
  },
  // Skills are new: the section is added with its text.
  {
    name: "section_added",
    previous: { cwd: "/w", toolSnippets: snip },
    current: { cwd: "/w", toolSnippets: snip, skills },
  },
  // The preamble is the custom prompt: it changes with it.
  {
    name: "preamble_changed",
    previous: { cwd: "/w", customPrompt: "Be a pirate." },
    current: { cwd: "/w", customPrompt: "Be a pirate!" },
  },
  // The working directory is a section of its own.
  { name: "cwd_changed", previous: { cwd: "/w", toolSnippets: snip }, current: { cwd: "/w2", toolSnippets: snip } },
  // The addendum is gone.
  {
    name: "addendum_removed",
    previous: { cwd: "/w", toolSnippets: snip, appendSystemPrompt: "Extra <text>" },
    current: { cwd: "/w", toolSnippets: snip },
  },
  // An extension section is gone.
  {
    name: "custom_section_removed",
    previous: { cwd: "/w", toolSnippets: snip, sections: { zeta: "Z" } },
    current: { cwd: "/w", toolSnippets: snip },
  },
  // Another reader tool changes the skill hint, and with it the skills section.
  {
    name: "skills_reader_changed",
    previous: { cwd: "/w", selectedTools: ["read"], toolSnippets: snip, skills },
    current: { cwd: "/w", selectedTools: ["bash"], toolSnippets: snip, skills },
  },
];

const out = cases.map(({ name, previous, current }) => {
  const previousSections = previous === null ? {} : buildSystemPromptSections(previous);
  const currentSections = buildSystemPromptSections(current);
  const patch = diffSystemPromptSections(previousSections, currentSections);
  return {
    name,
    previous,
    current,
    patch: patch ?? null,
    keys: patch === undefined ? [] : Object.keys(patch),
  };
});
process.stdout.write(JSON.stringify({ oracle: "pi 1.4.0 system-prompt.js diffSystemPromptSections", cases: out }, null, 1) + "\n");
