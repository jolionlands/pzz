// Oracle for the Pi 1.4.0 system prompt builder. Runs the shipped
// .pi-ref/1.4.0/pi-coding-agent/dist/core/system-prompt.js and prints the reference JSON
// that src/core/pi_prompt_reference.json pins.
//
// Usage: node tools/pi_prompt_oracle.mjs > src/core/pi_prompt_reference.json
//
// Resolution stubs (module loader hook below); nothing the builder computes is stubbed:
//   "@earendil-works/pi-ai"  -> pi-ai/dist/utils/text.js (the real getSystemMessageText)
//   "../config.js"           -> only getReadmePath/getDocsPath/getExamplesPath (fixed
//                               package dir /pi) plus CONFIG_DIR_NAME/getAgentDir, which
//                               skills.js imports for its loaders, unused by formatSkillsForPrompt
//   "ignore", "yaml", "cross-spawn" -> inert factories, used only by skill file loading and frontmatter
//                               parsing, never by the prompt builder or formatSkillsForPrompt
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
export async function resolve(specifier, context, next) {
  if (stubs[specifier]) return { url: stubs[specifier], shortCircuit: true };
  if (specifier === "../config.js" && context.parentURL?.endsWith("/core/system-prompt.js")) return { url: config, shortCircuit: true };
  if (specifier === "../config.js" && context.parentURL?.endsWith("/core/skills.js")) return { url: config, shortCircuit: true };
  return next(specifier, context);
}
`;
register("data:text/javascript," + encodeURIComponent(hooks));

const core = pathToFileURL(path.join(root, "pi-coding-agent/dist/core/system-prompt.js")).href;
const { buildSystemPrompt, buildSystemPromptSections, buildSystemPromptState } = await import(core);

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
const toolGuidelines = {
  read: ["Use read to examine files instead of cat or sed.", "  Use read to examine files instead of cat or sed.  "],
  edit: ["Use edit for precise changes", "Be concise in your responses"],
  write: ["", "   "],
};

const cases = [
  { name: "default_tools", input: { cwd: "/work", toolSnippets: snip } },
  { name: "default_no_snippets", input: { cwd: "/work" } },
  { name: "custom_tools_grep", input: { cwd: "/work", selectedTools: ["read", "grep", "bash"], toolSnippets: snip } },
  { name: "custom_tools_powershell", input: { cwd: "C:\\work", selectedTools: ["powershell", "read"], toolSnippets: { read: "r", powershell: "p" } } },
  { name: "custom_tools_bash_powershell", input: { cwd: "/w", selectedTools: ["bash", "powershell"], toolSnippets: snip } },
  { name: "no_tools", input: { cwd: "/w", selectedTools: [], toolSnippets: snip } },
  { name: "tool_and_prompt_guidelines", input: { cwd: "/w", toolSnippets: snip, toolGuidelines, promptGuidelines: ["  extra rule ", "extra rule", "", "Show file paths clearly when working with files"] } },
  { name: "hidden_tool", input: { cwd: "/w", toolSnippets: snip, hiddenTools: ["edit"], toolGuidelines } },
  { name: "context_files", input: { cwd: "/w", toolSnippets: snip, contextFiles: ctx } },
  { name: "skills_read", input: { cwd: "/w", toolSnippets: snip, skills } },
  { name: "skills_bash", input: { cwd: "/w", selectedTools: ["bash"], toolSnippets: snip, skills } },
  { name: "skills_indirect", input: { cwd: "/w", selectedTools: ["read", "bash", "edit"], hiddenTools: ["read", "bash"], toolSnippets: snip, skills } },
  { name: "skills_no_reader", input: { cwd: "/w", selectedTools: ["edit"], toolSnippets: snip, skills } },
  { name: "skills_all_disabled", input: { cwd: "/w", toolSnippets: snip, skills: [skills[1]] } },
  { name: "append", input: { cwd: "/w", toolSnippets: snip, appendSystemPrompt: "Extra <text>" } },
  { name: "append_empty", input: { cwd: "/w", toolSnippets: snip, appendSystemPrompt: "" } },
  { name: "custom_prompt", input: { cwd: "/w", customPrompt: "Be a pirate." } },
  { name: "custom_prompt_full", input: { cwd: "C:\\w", customPrompt: "Be a pirate.", appendSystemPrompt: "More.", contextFiles: ctx, skills, toolSnippets: snip } },
  { name: "custom_prompt_empty", input: { cwd: "/w", customPrompt: "", toolSnippets: snip } },
  { name: "custom_sections", input: { cwd: "/w", toolSnippets: snip, sections: { zeta: "Z", empty: "", "a-b_1": "A\nB" } } },
  { name: "everything", input: { cwd: "/w", toolSnippets: snip, toolGuidelines, promptGuidelines: ["pg"], appendSystemPrompt: "App", contextFiles: ctx, skills } },
];

const out = cases.map(({ name, input }) => {
  const sections = buildSystemPromptSections(input);
  return { name, input, sections, text: buildSystemPrompt(input), keys: Object.keys(sections) };
});
const forced = { name: "forced", input: { cwd: "/w", forceSystemPrompt: "FORCED" }, state: buildSystemPromptState({ cwd: "/w", forceSystemPrompt: "FORCED" }), text: buildSystemPrompt({ cwd: "/w", forceSystemPrompt: "FORCED" }) };
const invalid = ["Upper", "1x", "", "preamble", "a b", "x.y"].map((name) => {
  const input = { cwd: "/w", sections: { [name]: "v" } };
  let message = null;
  try { buildSystemPromptSections(input); } catch (e) { message = e.message; }
  return { name, message };
});
process.stdout.write(JSON.stringify({ oracle: "pi 1.4.0 system-prompt.js", cases: out, forced, invalid }, null, 1) + "\n");
