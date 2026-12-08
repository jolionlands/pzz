// Stand-in for the `openai` npm client, used only by tools/pi_responses_oracle/responses_oracle.mjs.
//
// pi-ai's openai-responses transport builds its request body itself and then hands the
// finished params to `client.responses.create(...).withResponse()`. This stub records the
// params object it is given and throws a plain Error (not a provider error, so
// retryProviderRequest with its default maxRetries 0 does not retry), which stops the
// transport before any socket work. The recorded params are exactly what pi-ai 1.4.0 would
// have handed the SDK to send.
export default class OpenAI {
  constructor(options) {
    this.options = options;
    this.responses = {
      create: (params) => {
        globalThis.__p20_capture = params;
        return {
          withResponse: async () => {
            throw new Error("p20-oracle-captured");
          },
        };
      },
    };
  }
}
