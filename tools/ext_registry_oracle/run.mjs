#!/usr/bin/env node
// Extension registry oracle: the actual Pi 0.85.1 loader, runner and
// AgentSession registry, selection and prompt behaviour.
//
// Usage:
//   node --permission --allow-fs-read=<pi-root> --allow-fs-read=<oracle-dir> \
//        --allow-fs-read=<node.exe> --allow-fs-read=<out-dir> \
//        --allow-fs-write=<out-dir> \
//        tools/ext_registry_oracle/run.mjs <pi-package-root> <out-dir> [options]
//
// Options:
//   --list                 print the scenario ids and exit
//   --only <id>            run a single scenario
//   --check <reference>    recompute and compare with a captured reference
//   --check-mutated <ref>  the negative control: the comparison must fail
//
// The oracle starts no process, opens no socket and reads no credential. It
// redirects HOME, the agent dir and the temp dirs at a synthetic profile
// before it imports Pi, because those are module constants computed at import
// time.
//
// Exit codes:
//   0  the run finished and (with --check) the reference matched
//   1  a check mismatch, or the mutation control detected the difference
//   2  the run is invalid: a case failed, a scenario expectation did not hold,
//      or a budget was exhausted. Such a run must not be captured.
//   3  a pin mismatch, before any Pi module was imported
//   4  the pinned Pi modules could not be imported
//   5  a self control failed (the normalizer control, or the mutation control)
import {createHash} from "node:crypto";
import {mkdirSync, readFileSync, writeFileSync} from "node:fs";
import path from "node:path";
import {fileURLToPath} from "node:url";

import {EXCLUSIONS, SCENARIOS} from "./scenarios.mjs";
import {captureError} from "./lib/errors.mjs";
import {evaluateExpectations, normalizerControl} from "./lib/expectations.mjs";
import {applySyntheticEnv, makeNormalizer, materializeCase, prepareProfile} from "./lib/profile.mjs";
import {importPi, verifyPi, verifyRuntime} from "./lib/pi.mjs";
import {runLoaderCase} from "./lib/loader-layer.mjs";
import {runSessionCase} from "./lib/session-layer.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));
const PINS = JSON.parse(readFileSync(path.join(here, "pins.json"), "utf8"));

const CASE_TIMEOUT_MS = 30_000;
const RUN_TIMEOUT_MS = 600_000;

function parseArgs(argv) {
    const args = {positional: [], list: false, only: null, check: null, checkMutated: null};
    for (let i = 0; i < argv.length; i += 1) {
        const arg = argv[i];
        if (arg === "--list") args.list = true;
        else if (arg === "--only") args.only = argv[++i];
        else if (arg === "--check") args.check = argv[++i];
        else if (arg === "--check-mutated") args.checkMutated = argv[++i];
        else if (arg.startsWith("--")) throw new Error(`unknown option: ${arg}`);
        else args.positional.push(arg);
    }
    return args;
}

function withTimeout(promise, ms, label) {
    let timer;
    const timeout = new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`timeout after ${ms} ms: ${label}`)), ms);
    });
    return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function sha256(text) {
    return createHash("sha256").update(text).digest("hex");
}

/// One value is changed so that a comparison against a reference must fail.
/// The mutation is applied to the reference, never to the observation.
function mutateReference(text) {
    const parsed = JSON.parse(text);
    const cases = parsed.cases ?? [];
    for (const entry of cases) {
        const names = entry.observed?.session?.active_names;
        if (Array.isArray(names) && names.length > 0) {
            names[0] = `${names[0]}_mutated`;
            return JSON.stringify(parsed, null, 2) + "\n";
        }
    }
    for (const entry of cases) {
        const registered = entry.observed?.loader?.all_registered_tools;
        if (Array.isArray(registered) && registered.length > 0) {
            registered[0] = {...registered[0], name: `${registered[0].name}_mutated`};
            return JSON.stringify(parsed, null, 2) + "\n";
        }
    }
    throw new Error("no observation to mutate in the reference");
}

/// The complete system prompt stays in the raw case record. The byte-compared
/// reference keeps the validated sections only, because the prompt carries the
/// documentation paths of the Pi package.
function withoutRawPrompt(record) {
    if (!record?.session || record.session.raw_system_prompt === undefined) return record;
    const copy = {...record, session: {...record.session}};
    delete copy.session.raw_system_prompt;
    return copy;
}

async function main() {
    const args = parseArgs(process.argv.slice(2));
    if (args.list) {
        for (const scenario of SCENARIOS) console.log(`${scenario.group}\t${scenario.id}`);
        console.log(`cases\t${SCENARIOS.length}`);
        return 0;
    }
    const [piRoot, outDir] = args.positional;
    if (!piRoot || !outDir) {
        console.error("usage: run.mjs <pi-package-root> <out-dir> [--list|--only <id>|--check <ref>|--check-mutated <ref>]");
        return 2;
    }
    const resolvedPiRoot = path.resolve(piRoot);
    const resolvedOutDir = path.resolve(outDir);
    mkdirSync(resolvedOutDir, {recursive: true});

    // 1. The runtime and the package must be the pinned ones, before any Pi
    //    module is imported.
    const runtimeCheck = verifyRuntime(PINS);
    const piCheck = verifyPi(resolvedPiRoot, PINS);
    if (runtimeCheck.problems.length > 0 || piCheck.problems.length > 0) {
        console.error("pin mismatch; refusing to run:");
        for (const problem of [...runtimeCheck.problems, ...piCheck.problems]) console.error(`  ${problem}`);
        return 3;
    }

    // 2. The synthetic profile and the redirected environment, before the
    //    first import of Pi.
    const profile = prepareProfile(resolvedOutDir);
    applySyntheticEnv(profile);

    // 3. The real Pi modules.
    let pi;
    try {
        pi = await importPi(resolvedPiRoot, piCheck.files);
    } catch (error) {
        console.error("failed to import the pinned Pi modules:");
        console.error(`  ${captureError(error)?.message ?? String(error)}`);
        return 4;
    }

    const normalize = makeNormalizer(profile, resolvedPiRoot);

    // 4. The normalizer self control. A broken normalisation is a control
    //    failure, not a case result.
    const control = normalizerControl(normalize);
    if (!control.ok) {
        console.error("the normalizer control failed:");
        for (const check of control.checks) if (!check.ok) console.error(`  ${check.check}`);
        return 5;
    }

    const selected = args.only ? SCENARIOS.filter((s) => s.id === args.only) : SCENARIOS;
    if (args.only && selected.length === 0) {
        console.error(`unknown scenario: ${args.only}`);
        return 2;
    }

    const rawDir = path.join(resolvedOutDir, "raw");
    mkdirSync(rawDir, {recursive: true});

    const started = Date.now();
    const cases = [];
    let invalid = false;
    const invalidReasons = [];
    for (const scenario of selected) {
        if (Date.now() - started > RUN_TIMEOUT_MS) {
            invalid = true;
            invalidReasons.push(`the run budget of ${RUN_TIMEOUT_MS} ms was exhausted before ${scenario.id}`);
            console.error(invalidReasons[invalidReasons.length - 1]);
            break;
        }
        // Each case gets its own copies of the fixture files, so no factory
        // result can survive from another case.
        globalThis.__pz_ext_registry_probe = undefined;
        let materialized;
        try {
            materialized = materializeCase(profile, scenario, scenario.fixtures);
        } catch (error) {
            // The case directory could not be materialised safely. Nothing is
            // deleted and the run is invalid.
            invalid = true;
            invalidReasons.push(`${scenario.id}: ${captureError(error)?.message ?? String(error)}`);
            console.error(invalidReasons[invalidReasons.length - 1]);
            continue;
        }
        let record;
        try {
            const work = scenario.layer === "loader"
                ? runLoaderCase({pi, profile, cwd: materialized.cwd, extensionPaths: materialized.extensionPaths})
                : runSessionCase({
                    pi,
                    profile,
                    cwd: materialized.cwd,
                    extensionPaths: materialized.extensionPaths,
                    sessionOptions: scenario.sessionOptions ?? {},
                    steps: scenario.steps ?? [],
                });
            record = await withTimeout(work, CASE_TIMEOUT_MS, scenario.id);
        } catch (error) {
            record = {fatal: captureError(error)};
        }
        const normalized = normalize(record);
        const violations = evaluateExpectations(scenario, normalized);
        const entry = {
            id: scenario.id,
            group: scenario.group,
            layer: scenario.layer,
            fixtures: scenario.fixtures,
            session_options: scenario.sessionOptions ?? {},
            steps: scenario.steps ?? [],
            expect: scenario.expect ?? null,
            note: scenario.note ?? null,
            // The empty .git markers that stop the pinned ancestor walk inside
            // the synthetic tree. They are markers, not repositories.
            fixture_git_markers: normalize(materialized.gitMarkers),
            observed: withoutRawPrompt(normalized),
            expectation_violations: violations,
        };
        cases.push(entry);
        // The raw record keeps everything, including the complete system
        // prompt.
        writeFileSync(path.join(rawDir, `${scenario.id}.json`), JSON.stringify(normalized, null, 2) + "\n");

        if (normalized.fatal) {
            invalid = true;
            invalidReasons.push(`${scenario.id}: the case failed: ${normalized.fatal.message ?? "unknown"}`);
            console.log(`${scenario.id}: fatal`);
            continue;
        }
        if (violations.length > 0) {
            invalid = true;
            for (const violation of violations) {
                invalidReasons.push(`${scenario.id}: expectation ${violation.expectation} failed`);
            }
            console.log(`${scenario.id}: invalid (${violations.length} expectation violations)`);
            continue;
        }
        console.log(`${scenario.id}: ok`);
    }

    const document = {
        schema: "pz-ext-registry-oracle/v1",
        generatedBy: "tools/ext_registry_oracle/run.mjs",
        runtime: {
            node: process.version,
            nodeExecPathSha256: runtimeCheck.execSha256,
        },
        pi: {
            packageVersion: piCheck.version,
            files: piCheck.files,
        },
        normalizer_control: control,
        exclusions: EXCLUSIONS,
        caseCount: cases.length,
        cases,
    };
    const output = JSON.stringify(document, null, 2) + "\n";
    writeFileSync(path.join(resolvedOutDir, "registry.json"), output);
    writeFileSync(
        path.join(resolvedOutDir, "run.json"),
        JSON.stringify(
            {
                schema: "pz-ext-registry-oracle-run/v1",
                startedUtc: new Date(started).toISOString(),
                finishedUtc: new Date().toISOString(),
                argv: process.argv.slice(1),
                caseCount: cases.length,
                registrySha256: sha256(output),
                excludedSubjects: EXCLUSIONS.map((entry) => entry.subject),
                invalid,
                invalidReasons,
            },
            null,
            2,
        ) + "\n",
    );

    if (invalid) {
        // An invalid run never reports a match and never produces a reference.
        console.error("the run is invalid; the output must not be captured as a reference:");
        for (const reason of invalidReasons) console.error(`  ${reason}`);
        return 2;
    }
    if (args.check) {
        const expected = readFileSync(path.resolve(args.check), "utf8");
        if (expected === output) {
            console.log(`exact oracle match: ${cases.length} cases; sha256 ${sha256(output)}`);
            return 0;
        }
        console.error(`oracle mismatch against ${args.check}`);
        return 1;
    }
    if (args.checkMutated) {
        // The control needs a pristine baseline: without an exact match the
        // mutation proves nothing.
        const pristine = readFileSync(path.resolve(args.checkMutated), "utf8");
        if (pristine !== output) {
            console.error(
                `the pristine baseline does not match ${args.checkMutated}; the mutation control cannot be evaluated`,
            );
            return 1;
        }
        const mutated = mutateReference(pristine);
        if (mutated === output) {
            console.error("mutation control failed: the mutated reference still matches the observation");
            return 5;
        }
        console.log(`mutation control: the mutated reference does not match (${cases.length} cases)`);
        return 1;
    }
    console.log(`${cases.length} cases; sha256 ${sha256(output)}`);
    return 0;
}

process.exitCode = await main();
