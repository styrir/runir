/**
 * Serializes a chat-completions body for its destination. Gateways take the body
 * as built. OpenAI itself takes neither the gateway's "openai/" model prefix nor
 * max_tokens, and a Luna model accepts a set temperature only without reasoning.
 */
export function chatRequestBody(baseUrl: string, body: Record<string, unknown>): string {
  if (!baseUrl.startsWith("https://api.openai.com/")) return JSON.stringify(body);
  const { max_tokens, temperature, ...rest } = body;
  const model = String(body.model).replace(/^openai\//, "");
  const keepTemperature = !model.includes("-luna") || body.reasoning_effort === "none";
  return JSON.stringify({ ...rest, model, max_completion_tokens: max_tokens,
    ...(keepTemperature ? { temperature } : {}) });
}
