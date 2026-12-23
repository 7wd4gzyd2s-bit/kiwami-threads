// Claude API 呼び出し（Anthropic Messages API）
import type { Fetch } from "./threads.ts";

export class ClaudeClient {
  private apiKey: string;
  private fetchFn: Fetch;
  constructor(apiKey: string, fetchFn: Fetch) { this.apiKey = apiKey; this.fetchFn = fetchFn; }

  async complete(model: string, system: string, user: string, maxTokens = 400): Promise<string> {
    const res = await this.fetchFn("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": this.apiKey, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({ model, max_tokens: maxTokens, temperature: 0.7, system, messages: [{ role: "user", content: user }] }),
    });
    const j: any = await res.json().catch(() => null);
    if (!res.ok) throw new Error(`Claude API ${res.status}: ${String(j?.error?.message ?? "").slice(0, 200)}`);
    return (j?.content ?? []).filter((b: any) => b.type === "text").map((b: any) => b.text).join("");
  }
}
