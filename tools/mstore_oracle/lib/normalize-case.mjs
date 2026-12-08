/** Normalize only fields whose semantics establish OS-assigned identity. */
export function normalizeCase(normalizer, testCase, group) {
	const value = normalizer.value({ id: testCase.id, group, layer: testCase.layer, input: testCase.input, observed: testCase.observed });
	const dynamicStatus = group === "S3" && ["self", "parent", "live-child", "exited-child"].includes(value.input.pidSource)
		|| group === "S4" && ["alive-pid", "stale-pid"].includes(value.input.state);
	if (dynamicStatus) {
		const pid = value.observed.pid;
		value.observed.pid = normalizer.pid(pid);
		if (typeof value.observed.text === "string") value.observed.text = value.observed.text.replace(`PID ${pid}`, `PID ${normalizer.pid(pid)}`);
	}
	if (group === "S5") {
		const expectedPidContent = value.input.pidFileContent;
		value.input.pidFileContent = normalizer.pidFileContent(expectedPidContent);
		value.observed.pidFileContent = normalizer.pidFileContent(value.observed.pidFileContent, expectedPidContent);
		for (const call of value.observed.spawnCalls) call.pid = normalizer.pid(call.pid);
	}
	return value;
}
