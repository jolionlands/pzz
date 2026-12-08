// Stand-in for the `openai` npm package, used by `p19_140_oracle.mjs`: records the client options
// pi builds (identity, attribution and session-affinity headers) and the request params it would
// post, then answers with one finished chunk.
let captured = null;

export function takeCaptured() {
    const c = captured;
    captured = null;
    return c;
}

export default class OpenAI {
    constructor(opts) {
        this.opts = opts;
    }
}

const completions = {
    create(params, requestOptions) {
        captured = { params, requestOptions, clientOptions: this.client.opts };
        const chunks = [
            { choices: [{ index: 0, delta: { content: "ok" }, finish_reason: null }] },
            { choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
        ];
        const data = {
            async *[Symbol.asyncIterator]() {
                for (const chunk of chunks) yield chunk;
            },
        };
        return {
            withResponse: async () => ({ data, response: { status: 200, headers: new Map() } }),
        };
    },
};

Object.defineProperty(OpenAI.prototype, "chat", {
    get() {
        return { completions: Object.create(completions, { client: { value: this } }) };
    },
});
