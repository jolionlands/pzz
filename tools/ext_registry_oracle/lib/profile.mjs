// Synthetic profile handling for the extension registry oracle.
//
// Nothing here touches a real profile: the agent dir, HOME, APPDATA and the
// temp dirs are created inside the output directory and the environment is
// redirected before the first import of Pi, because the agent dir and the
// config dir are module constants computed at import time.
import {cpSync, mkdirSync, rmSync} from "node:fs";
import path from "node:path";
import {fileURLToPath} from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));

export const oracleDir = path.resolve(here, "..");
export const fixtureDir = path.join(oracleDir, "fixtures");

/// The synthetic profile tree.
export function prepareProfile(outDir) {
    const root = path.join(outDir, "profile");
    const homeDir = path.join(root, "home");
    const agentDir = path.join(homeDir, ".pi", "agent");
    const casesDir = path.join(root, "cases");
    for (const dir of [homeDir, agentDir, path.join(agentDir, "extensions"), casesDir]) {
        mkdirSync(dir, {recursive: true});
    }
    return {
        root,
        homeDir,
        agentDir,
        casesDir,
        extensionsDir: path.join(agentDir, "extensions"),
    };
}

/// Redirect the process environment at the synthetic profile. Must run before
/// Pi is imported.
export function applySyntheticEnv(profile) {
    const tempDir = path.join(profile.homeDir, "tmp");
    process.env.HOME = profile.homeDir;
    process.env.USERPROFILE = profile.homeDir;
    process.env.APPDATA = path.join(profile.homeDir, "AppData", "Roaming");
    process.env.LOCALAPPDATA = path.join(profile.homeDir, "AppData", "Local");
    process.env.XDG_CONFIG_HOME = path.join(profile.homeDir, ".config");
    process.env.TEMP = tempDir;
    process.env.TMP = tempDir;
    process.env.TZ = "UTC";
    process.env.PI_CODING_AGENT_DIR = profile.agentDir;
    mkdirSync(tempDir, {recursive: true});
}

/// One case gets its own cwd and its own copy of the fixture files, so the
/// extension module cache cannot carry a factory result from another case.
///
/// The recursive delete is guarded: the resolved case directory must be a
/// strict descendant of the profile's cases directory. An empty id, an id with
/// a separator, an id that escapes the tree, or a case directory that resolves
/// onto the cases root itself is refused before anything is deleted.
///
/// The pinned package manager walks up from a directory until it finds a
/// `.git` entry (`package-manager.js` `findGitRepoRoot`), and the ancestor
/// walk stops at that root (`collectAncestorAgentsSkillDirs`). Above the
/// output directory the permission model denies the read, so the walk has to
/// stop inside the synthetic tree. An empty `.git` **directory** is therefore
/// materialised as a marker in the case working directory and in the
/// synthetic agent and home directories.
///
/// The marker is a marker only: it holds no repository data, no git command is
/// run, no repository metadata is read and no repository semantics are
/// claimed. It exists so the real ancestor walk terminates inside the
/// synthetic tree.
export function materializeCase(profile, caseDef, fixtureNames) {
    const casesRoot = path.resolve(profile.casesDir);
    const id = caseDef.id ?? "";
    if (typeof id !== "string" || id.length === 0) {
        throw new Error("refusing to materialize a case without an id");
    }
    if (id !== path.basename(id) || id === "." || id === "..") {
        throw new Error(`refusing to materialize a case with an unsafe id: ${JSON.stringify(id)}`);
    }
    const caseDir = path.resolve(casesRoot, id);
    const relative = path.relative(casesRoot, caseDir);
    if (relative.length === 0 || relative.startsWith("..") || path.isAbsolute(relative)) {
        throw new Error(`refusing to materialize a case outside the cases directory: ${JSON.stringify(id)}`);
    }
    const cwd = path.join(caseDir, "cwd");
    const extDir = path.join(caseDir, "ext");
    rmSync(caseDir, {recursive: true, force: true});
    mkdirSync(cwd, {recursive: true});
    mkdirSync(extDir, {recursive: true});
    const extensionPaths = [];
    for (const name of fixtureNames) {
        const target = path.join(extDir, name);
        cpSync(path.join(fixtureDir, name), target);
        extensionPaths.push(target);
    }
    const gitMarkers = [];
    for (const dir of [cwd, profile.agentDir, profile.homeDir]) {
        const marker = path.join(dir, ".git");
        mkdirSync(marker, {recursive: true});
        gitMarkers.push(marker);
    }
    return {caseDir, cwd, extDir, extensionPaths, gitMarkers};
}

/// Replace machine-specific absolute paths with stable labels so the captured
/// reference is byte-stable across runs and machines. Nothing else is
/// normalised: every observed value is stored raw.
///
/// The walk is prototype safe: the result objects have no prototype, and every
/// key is defined as an own property. A key named `__proto__` therefore stays
/// an own key with its own value instead of changing the prototype of the
/// object that carries it.
export function makeNormalizer(profile, piRoot) {
    const substitutions = [
        [profile.casesDir, "<cases>"],
        [profile.homeDir, "<home>"],
        [profile.root, "<profile>"],
    ];
    if (piRoot) substitutions.push([path.resolve(piRoot), "<pi-root>"]);
    const walk = (value) => {
        if (typeof value === "string") {
            let out = value;
            for (const [from, to] of substitutions) out = out.split(from).join(to);
            return out;
        }
        if (Array.isArray(value)) return value.map(walk);
        if (value && typeof value === "object") {
            const out = Object.create(null);
            for (const key of Object.keys(value)) {
                Object.defineProperty(out, key, {
                    value: walk(value[key]),
                    enumerable: true,
                    writable: true,
                    configurable: true,
                });
            }
            return out;
        }
        return value;
    };
    return walk;
}
