// Pi extension, installed by the Coder template: a fixed output cap for the lab's models.
//
// Pi fits each request's max_tokens into what it estimates is left of the context window
// (clampMaxTokensToContext), and the estimate counts the last turn's reasoning, which Qwen's
// chat template drops from the next prompt. Near a full window that leaves a sliver: the model
// spends it thinking and the turn ends with no answer and no tool call (what crashed Kilo, which
// clamps the same way). Ollama ends a reply at its real window by itself, so requests to the lab
// provider get the model's configured maxTokens (models.json) instead. A runaway reply still
// stops at that cap; the cap just doesn't shrink as the session grows. pi-continuity recovers a
// turn that does hit it.
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const PROVIDER = "lab";

export default function (pi: ExtensionAPI) {
  pi.on("before_provider_request", (event, ctx) => {
    if (ctx.model?.provider !== PROVIDER) return undefined;
    const payload = event.payload as Record<string, unknown> | null;
    if (!payload || typeof payload !== "object" || typeof payload.model !== "string") return undefined;
    const cap = ctx.modelRegistry.find(PROVIDER, payload.model)?.maxTokens;
    if (!cap) return undefined;
    const field = "max_tokens" in payload ? "max_tokens" : "max_completion_tokens" in payload ? "max_completion_tokens" : null;
    if (!field || payload[field] === cap) return undefined;
    return { ...payload, [field]: cap };
  });
}
