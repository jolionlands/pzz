//! Provider layer: LLM API clients, auth, streaming, retry.
pub const retry = @import("providers/retry.zig");
pub const types = @import("providers/types.zig");
pub const stream_parse = @import("providers/stream_parse.zig");
pub const client = @import("providers/client.zig");
pub const proc_transport = @import("providers/proc_transport.zig");
pub const auth = @import("providers/auth.zig");
pub const oauth_callback = @import("providers/oauth_callback.zig");
pub const http_client = @import("providers/http_client.zig");
pub const anthropic = @import("providers/anthropic.zig");
pub const openai = @import("providers/openai.zig");
pub const openai_compat = @import("providers/openai_compat.zig");
pub const pi_wire = @import("providers/pi_wire.zig");
/// P04: the Laguna sampling rule of the owner's `laguna-sampling.ts`.
pub const laguna_sampling = @import("providers/laguna_sampling.zig");
pub const openai_responses = @import("providers/openai_responses.zig");
pub const codex = @import("providers/codex.zig");
pub const mistral = @import("providers/mistral.zig");
pub const bedrock = @import("providers/bedrock.zig");
pub const azure = @import("providers/azure.zig");
pub const azure_openai_config = @import("providers/azure_openai_config.zig");
pub const meta = @import("providers/meta.zig");
pub const typesafe = @import("providers/typesafe.zig");
pub const openrouter_api = @import("providers/openrouter_api.zig");
pub const opencode_headers = @import("providers/opencode_headers.zig");
pub const pi_messages = @import("providers/pi_messages.zig");
pub const decisions = @import("providers/decisions.zig");
pub const classifier = @import("providers/classifier.zig");
pub const system_one = @import("providers/system_one.zig");
pub const google = @import("providers/google.zig");
/// Pi 1.4.0's removed Cloud Code Assist providers: `google-gemini-cli` (P08)
/// and `google-antigravity` (P07).
pub const code_assist = @import("providers/code_assist.zig");
pub const code_assist_defs = @import("providers/code_assist_defs.zig");
pub const models = @import("providers/models.zig");
pub const model_id = @import("providers/model_id.zig");
pub const models_json = @import("providers/models_json.zig");
pub const pi_auth = @import("providers/pi_auth.zig");
pub const anthropic_pi = @import("providers/anthropic_pi.zig");

/// The dialects pi 1.4.0 speaks, and the writer module each one waits for.
///
/// A dialect's writer is null until its writer lands: the Pi gate opens one
/// dialect at a time, as each Pi-shaped writer lands.
pub const dialects = models_json.dialects;

const c = @import("providers/api.zig");

pub const Role = c.Role;
pub const Request = c.Request;
pub const Msg = c.Msg;
pub const Section = c.Section;
pub const Thinking = c.Thinking;
pub const Part = c.Part;
pub const ImagePart = c.ImagePart;
pub const Tool = c.Tool;
pub const ToolCall = c.ToolCall;
pub const ToolResult = c.ToolResult;
pub const Opts = c.Opts;
pub const Event = c.Event;
pub const Usage = c.Usage;
pub const Stop = c.Stop;
pub const StopReason = c.StopReason;
pub const Provider = c.Provider;
pub const Stream = c.Stream;
pub const Aborter = c.Aborter;
pub const AbortSlot = c.AbortSlot;
pub const CancelSrc = c.CancelSrc;
pub const CancelPoll = c.CancelPoll;
