// Stand-in for the `partial-json` package (streaming partial-JSON parse), used only by
// tools/pi_responses_oracle/responses_oracle.mjs. The oracle never streams a partial tool
// call, so a strict parse is enough.
export function parse(text) {
    return JSON.parse(text);
}
