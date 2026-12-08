// ESM loader hook for the Pi 1.4.0 anthropic-messages oracle.
//
// pi-ai's `api/anthropic-messages.js` keeps its request builder internal. The
// oracle needs to call it, so the hook appends one export line to that file
// and leaves every other module untouched. The builder's own code is not
// changed.

const TARGET = "api/anthropic-messages.js";

export async function load(url, context, nextLoad) {
    const result = await nextLoad(url, context);
    if (!url.endsWith(TARGET)) return result;
    const source = typeof result.source === "string"
        ? result.source
        : new TextDecoder().decode(result.source);
    return {
        ...result,
        source: source + "\nexport { buildParams };\n",
        shortCircuit: true,
    };
}
