/**
 * S7 — factory and module-cache semantics.
 *
 * The plugin factories freeze their module-level constants (`MSTORE_BIN`,
 * `REMOTE_CONFIG`, `SHARED_MEMORY`, `PID_FILE`) when the module is first
 * evaluated. These cases pin: the identity of the factory across two imports of
 * the same URL, the re-evaluation for a new URL, the frozen constants, the
 * error behaviour of the factory, and the order of the load-time side effect
 * (daemon spawn) relative to the tool registration.
 */

import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { PLUGIN_SOURCES, spyMode } from "../hooks.mjs";
import { makeHome, writeRemoteConfig, writeScenario, logPath, readInvocations, applyEnv } from "../sandbox.mjs";
import { loadPlugin, loadPluginUrl } from "../plugin.mjs";
import { makeCase, runCase } from "./_common.mjs";
import { events, resetTimeline } from "../timeline.mjs";

export const group = "S7";

export async function run(ctx) {
	const cases = [];
	spyMode.value = true;
	const home = makeHome("s7-home");
	const sharedHome = makeHome("s7-shared-home");
	writeRemoteConfig(sharedHome);
	const scenario = writeScenario({ stdout: [], exit: 0 });
	const log = logPath("s7");
	applyEnv({ PZ_FIXTURE_SCRIPT: scenario, PZ_FIXTURE_LOG: log });

	const env = { HOME: home, USERPROFILE: home, MSTORE_BIN: ctx.sandbox.fixturePath };

	// 1. The same module URL yields the same factory object.
	const url = `${pathToFileURL(PLUGIN_SOURCES.memory).href}?gen=s7-fixed`;
	const first = await loadPluginUrl("memory", url, env);
	const second = await loadPluginUrl("memory", url, env);
	cases.push(
		makeCase(`${group}-same-url-same-factory`, "factory", {
			plugin: "memory",
			note: "the module cache returns the same factory for the same URL",
		}, {
			sameFactoryObject: first.factory === second.factory,
			sameModuleNamespace: first.module === second.module,
			registeredToolCounts: [first.tools.length, second.tools.length],
			toolDefinitionEqual:
				JSON.stringify(first.tool.parameters) === JSON.stringify(second.tool.parameters) &&
				first.tool.description === second.tool.description,
		}),
	);

	// 2. A new module URL re-evaluates the constants.
	const localUrl = `${pathToFileURL(PLUGIN_SOURCES.memory).href}?gen=s7-local`;
	const sharedUrl = `${pathToFileURL(PLUGIN_SOURCES.memory).href}?gen=s7-shared`;
	const localInst = await loadPluginUrl("memory", localUrl, { ...env, HOME: home, USERPROFILE: home });
	const sharedInst = await loadPluginUrl("memory", sharedUrl, { ...env, HOME: sharedHome, USERPROFILE: sharedHome });
	cases.push(
		makeCase(`${group}-new-url-new-generation`, "factory", {
			plugin: "memory",
			note: "a new module URL re-evaluates the module-level constants",
		}, {
			differentFactoryObject: localInst.factory !== sharedInst.factory,
			localDescription: localInst.tool.description,
			sharedDescription: sharedInst.tool.description,
			descriptionDiffers: localInst.tool.description !== sharedInst.tool.description,
		}),
	);

	// 3. The constants stay frozen after the load.
	{
		const frozenHome = makeHome("s7-frozen-home");
		const frozenUrl = `${pathToFileURL(PLUGIN_SOURCES.memory).href}?gen=s7-frozen`;
		const frozenInst = await loadPluginUrl("memory", frozenUrl, {
			HOME: frozenHome,
			USERPROFILE: frozenHome,
			MSTORE_BIN: ctx.sandbox.fixturePath,
		});
		// Change the environment AFTER the module was evaluated.
		applyEnv({ MSTORE_BIN: join(ctx.sandbox.root, "bin", "does-not-exist") });
		const frozenLog = logPath("s7-frozen");
		applyEnv({ PZ_FIXTURE_LOG: frozenLog });
		const { invocations } = await runCase(frozenInst, { action: "stats" }, {
			scenario: { stdout: [], exit: 0 },
			name: `${group}-frozen-constants`,
		});
		cases.push(
			makeCase(`${group}-constants-frozen-after-load`, "factory", {
				plugin: "memory",
				note: "MSTORE_BIN is resolved at module load; a later env change is ignored",
			}, {
				invocationCount: invocations.length,
				spawnedDespiteChangedEnv: invocations.length > 0,
			}),
		);
		applyEnv({ MSTORE_BIN: ctx.sandbox.fixturePath });
	}

	// 4. The factory propagates a registration failure.
	{
		const throwingUrl = `${pathToFileURL(PLUGIN_SOURCES.memory).href}?gen=s7-throw`;
		applyEnv(env);
		const mod = await import(throwingUrl);
		let thrown = null;
		try {
			mod.default({
				registerTool() {
					throw new Error("registration refused");
				},
			});
		} catch (e) {
			thrown = e instanceof Error ? e.message : String(e);
		}
		cases.push(
			makeCase(`${group}-factory-throw-propagates`, "factory", {
				plugin: "memory",
				note: "the memory factory does not catch a failing registerTool",
			}, {
				thrown,
			}),
		);
	}

	// 5. `sleep_time` never fails the load because of the daemon.
	{
		const safeHome = makeHome("s7-safe-home");
		const safeUrl = `${pathToFileURL(PLUGIN_SOURCES.sleep_time).href}?gen=s7-safe`;
		applyEnv({
			HOME: safeHome,
			USERPROFILE: safeHome,
			MSTORE_BIN: join(ctx.sandbox.root, "bin", "does-not-exist"),
		});
		let thrown = null;
		let toolCount = null;
		try {
			const inst = await loadPluginUrl("sleep_time", safeUrl, {});
			toolCount = inst.tools.length;
		} catch (e) {
			thrown = e instanceof Error ? e.message : String(e);
		}
		cases.push(
			makeCase(`${group}-sleep-time-load-never-throws`, "factory", {
				plugin: "sleep_time",
				note: "a failing daemon spawn does not break the extension load",
			}, {
				thrown,
				registeredToolCount: toolCount,
			}),
		);
	}

	// 6. The daemon spawn happens BEFORE the tool registration.
	{
		const orderHome = makeHome("s7-order-home");
		const orderUrl = `${pathToFileURL(PLUGIN_SOURCES.sleep_time).href}?gen=s7-order`;
		resetTimeline();
		applyEnv({
			HOME: orderHome,
			USERPROFILE: orderHome,
			MSTORE_BIN: ctx.sandbox.fixturePath,
		});
		await loadPluginUrl("sleep_time", orderUrl, {});
		const timeline = events.map((e) =>
			e.kind === "spawn"
				? { kind: "spawn", args: e.args }
				: { kind: e.kind, name: e.name },
		);
		cases.push(
			makeCase(`${group}-daemon-spawn-before-registration`, "factory", {
				plugin: "sleep_time",
				note: "ensureDaemon() runs before pi.registerTool()",
			}, {
				timeline,
				spawnIndex: timeline.findIndex((e) => e.kind === "spawn"),
				registerIndex: timeline.findIndex((e) => e.kind === "registerTool"),
			}),
		);
	}

	applyEnv(env);
	spyMode.value = false;
	return { group, cases };
}
