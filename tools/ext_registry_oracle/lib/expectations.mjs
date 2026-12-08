// The expectation evaluation and the self controls of the oracle.
//
// A scenario may declare what it expects. Those declarations are authored in
// scenarios.mjs; they are never derived from a case id at run time, and an
// observation is never altered to fit a declaration. A declaration that does
// not hold invalidates the run: the reference must not be captured from a run
// whose own expectations failed.

/// Check a scenario's declarations against the raw observation.
export function evaluateExpectations(scenario, observed) {
    const violations = [];
    const expect = scenario.expect ?? {};

    // The extension load errors. The default is none; the factory failure
    // scenario declares its own count.
    const loadErrors = observed?.loader?.load_errors ?? observed?.session?.loader_errors ?? [];
    const expectedLoadErrors = expect.loader_errors ?? 0;
    if (loadErrors.length !== expectedLoadErrors) {
        violations.push({
            expectation: "loader_errors",
            expected: expectedLoadErrors,
            observed: loadErrors.length,
            detail: loadErrors,
        });
    }

    // The pre-bind probes: the extensions that must have observed the
    // not-yet-initialised action methods.
    const probes = observed?.loader?.prebind_probe ?? observed?.session?.prebind_probe ?? {};
    for (const id of expect.prebind_throws ?? []) {
        const probe = probes[id];
        if (!probe) {
            violations.push({
                expectation: "prebind_throws",
                expected: id,
                observed: null,
                detail: "no pre-bind probe was recorded for this extension",
            });
            continue;
        }
        for (const [op, outcome] of Object.entries(probe)) {
            if (!outcome?.threw) {
                violations.push({
                    expectation: "prebind_throws",
                    expected: `${id}.${op}`,
                    observed: outcome,
                    detail: "the pre-bind action did not throw",
                });
            }
        }
    }

    // The step failures. A step that fails is an operational failure unless
    // the scenario declares it.
    const stepFailures = (observed?.steps ?? []).filter((step) => step.ok === false).map((step) => step.op);
    const expectedStepFailures = expect.step_failures ?? [];
    const sameFailures =
        stepFailures.length === expectedStepFailures.length &&
        expectedStepFailures.every((op) => stepFailures.includes(op));
    if (!sameFailures) {
        violations.push({
            expectation: "step_failures",
            expected: expectedStepFailures,
            observed: stepFailures,
            detail: observed?.steps ?? null,
        });
    }

    // The operational errors of the layer, for example a conflict detection
    // that could not run.
    const operational = observed?.errors ?? [];
    if (operational.length > 0) {
        violations.push({
            expectation: "no_operational_error",
            expected: [],
            observed: operational,
            detail: operational,
        });
    }

    // The prompt sections. A session case must have produced both, and the
    // extraction must not have reported a problem.
    if (scenario.layer === "session") {
        for (const [key, label] of [["prompt_tool_block", "tool block"], ["prompt_guidelines_block", "guidelines block"]]) {
            const block = observed?.session?.[key];
            if (typeof block !== "string") {
                violations.push({
                    expectation: "prompt_sections",
                    expected: label,
                    observed: block ?? null,
                    detail: "the prompt section was not extracted",
                });
            }
        }
        const sectionErrors = observed?.session?.prompt_sections_errors ?? [];
        if (sectionErrors.length > 0) {
            violations.push({
                expectation: "prompt_sections",
                expected: "no extraction error",
                observed: sectionErrors,
                detail: sectionErrors,
            });
        }
    }

    return violations;
}

/// The normalizer self control: an own `__proto__` key, a `constructor` key,
/// a non-ASCII key and a nested `__proto__` key must all survive the walk, and
/// the prototype of the result must be untouched.
export function normalizerControl(normalize) {
    const input = {};
    Object.defineProperty(input, "__proto__", {
        value: {polluted: true},
        enumerable: true,
        writable: true,
        configurable: true,
    });
    input.constructor = "constructor value";
    input["ünïcødé"] = "unicode value";
    const nested = {inner: {}};
    Object.defineProperty(nested.inner, "__proto__", {
        value: {nested: true},
        enumerable: true,
        writable: true,
        configurable: true,
    });
    input.nested = nested;

    const out = normalize(input);
    const hasOwn = (object, key) => Object.prototype.hasOwnProperty.call(object, key);
    const checks = [
        {check: "the own __proto__ key survives", ok: hasOwn(out, "__proto__")},
        {check: "the own __proto__ value survives", ok: JSON.stringify(out["__proto__"]) === JSON.stringify({polluted: true})},
        {check: "the constructor key survives", ok: out.constructor === "constructor value"},
        {check: "the non-ASCII key survives", ok: out["ünïcødé"] === "unicode value"},
        {check: "the nested own __proto__ key survives", ok: hasOwn(out.nested.inner, "__proto__")},
        {check: "the nested own __proto__ value survives", ok: JSON.stringify(out.nested.inner["__proto__"]) === JSON.stringify({nested: true})},
        {check: "the result has no inherited prototype", ok: Object.getPrototypeOf(out) === null},
        {check: "no prototype pollution", ok: ({}).polluted === undefined && ({}).nested === undefined},
    ];
    return {checks, ok: checks.every((check) => check.ok)};
}
