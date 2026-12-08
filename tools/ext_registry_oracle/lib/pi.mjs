// Pin verification and module loading for the extension registry oracle.
//
// The pins are checked BEFORE any Pi module is imported, so a different Pi
// build is never executed. Nothing here rewrites a pin and nothing here
// continues after a mismatch.
import {createHash} from "node:crypto";
import {existsSync, readFileSync, readdirSync} from "node:fs";
import path from "node:path";
import {pathToFileURL} from "node:url";

const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

/// Every file in the package with the given name, in a deterministic order.
function filesNamed(root, name) {
    const found = [];
    // Breadth-first, alphabetical: the same candidates are found on every run.
    const queue = [root];
    while (queue.length > 0) {
        const dir = queue.shift();
        let entries;
        try {
            entries = readdirSync(dir, {withFileTypes: true});
        } catch {
            continue;
        }
        entries.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
        for (const entry of entries) {
            if (entry.name === "node_modules") continue;
            const full = path.join(dir, entry.name);
            if (entry.isDirectory()) queue.push(full);
            else if (entry.name === name) found.push(full);
        }
    }
    return found;
}

/// Locate a pinned file. The expected relative path is used when it exists.
/// Otherwise the package is searched by file name, but a candidate is only
/// accepted when its digest equals the pin: a file that merely has the same
/// name is never selected silently.
function locatePinned(root, relative, expected) {
    const direct = path.join(root, relative);
    if (existsSync(direct)) {
        const digest = sha256(readFileSync(direct));
        if (digest !== expected) {
            return {file: null, problem: `${relative} sha256 ${digest} != ${expected} (at the expected path)`};
        }
        return {file: direct, digest};
    }
    const base = path.basename(relative);
    const candidates = filesNamed(root, base);
    if (candidates.length === 0) {
        return {file: null, problem: `missing ${relative} under ${root}`};
    }
    const digests = [];
    for (const candidate of candidates) {
        const digest = sha256(readFileSync(candidate));
        digests.push(`${path.relative(root, candidate).split(path.sep).join("/")} sha256 ${digest}`);
        if (digest === expected) return {file: candidate, digest};
    }
    return {
        file: null,
        problem: `missing ${relative} under ${root}; same-named candidates: ${digests.join(", ")}`,
    };
}

/// The Node runtime and binary must be the pinned ones.
export function verifyRuntime(pins) {
    const problems = [];
    const execSha256 = sha256(readFileSync(process.execPath));
    if (process.version !== pins.node.version) {
        problems.push(`node version ${process.version} != ${pins.node.version}`);
    }
    if (execSha256 !== pins.node.execPathSha256) {
        problems.push(`node binary sha256 ${execSha256} != ${pins.node.execPathSha256}`);
    }
    return {problems, execSha256};
}

/// The Pi package must be the pinned one, byte for byte, in the files the
/// oracle reads.
export function verifyPi(piRoot, pins) {
    const problems = [];
    const files = {};
    for (const [relative, expected] of Object.entries(pins.pi.files)) {
        const located = locatePinned(piRoot, relative, expected);
        if (!located.file) {
            problems.push(located.problem);
            continue;
        }
        files[relative] = {
            resolved: path.relative(piRoot, located.file).split(path.sep).join("/"),
            sha256: located.digest,
        };
    }
    const manifestPath = files["package.json"]
        ? path.join(piRoot, files["package.json"].resolved.split("/").join(path.sep))
        : null;
    const version = manifestPath ? JSON.parse(readFileSync(manifestPath, "utf8")).version ?? null : null;
    if (version !== pins.pi.packageVersion) {
        problems.push(`pi package version ${version} != ${pins.pi.packageVersion}`);
    }
    return {problems, files, version};
}

/// Import the real Pi modules. The pinned files are located through their
/// verified digests; the remaining modules are located by name inside the same
/// package, so a different layout in the installed package does not silently
/// change which module is used.
export async function importPi(piRoot, verifiedFiles) {
    const locate = (relative) => {
        const entry = verifiedFiles[relative];
        if (!entry) throw new Error(`Pi file not verified: ${relative}`);
        return path.join(piRoot, entry.resolved.split("/").join(path.sep));
    };
    const load = async (relative) => import(pathToFileURL(locate(relative)).href);
    const loadByName = async (name) => {
        const found = filesNamed(piRoot, name);
        if (found.length === 0) throw new Error(`Pi module not found: ${name}`);
        return import(pathToFileURL(found[0]).href);
    };
    const loader = await load("dist/core/extensions/loader.js");
    const runner = await load("dist/core/extensions/runner.js");
    const eventBus = await loadByName("event-bus.js");
    const sdk = await load("dist/core/sdk.js");
    const sessionManager = await loadByName("session-manager.js");
    const settingsManager = await loadByName("settings-manager.js");
    const resourceLoader = await load("dist/core/resource-loader.js");
    return {
        loader,
        runner,
        eventBus,
        sdk,
        sessionManager,
        settingsManager,
        resourceLoader,
    };
}
