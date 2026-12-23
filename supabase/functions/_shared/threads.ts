// Threads 公式API（graph.threads.net）だけを使う。スクレイピングや非公式な操作はしない。

export type Fetch = (url: string, init?: RequestInit) => Promise<Response>;
export class ApiError extends Error {
  status: number;
  retryable: boolean;
  constructor(message: string, status: number, retryable: boolean) { super(message); this.status = status; this.retryable = retryable; }
}

const BASE = "https://graph.threads.net/v1.0";

export class ThreadsClient {
  private token: string;
  private fetchFn: Fetch;
  private sleep: (ms: number) => Promise<void>;
  constructor(token: string, fetchFn: Fetch, sleep: (ms: number) => Promise<void> = (ms) => new Promise((r) => setTimeout(r, ms))) {
    this.token = token; this.fetchFn = fetchFn; this.sleep = sleep;
  }

  private async call(path: string, params: Record<string, string>, method: "GET" | "POST" = "GET"): Promise<any> {
    const u = new URL(path.startsWith("http") ? path : BASE + path);
    const body = new URLSearchParams(params);
    // トークンは URL に載せず Authorization ヘッダーで送る
    const headers: Record<string, string> = { Authorization: `Bearer ${this.token}` };
    let res: Response;
    if (method === "GET") {
      for (const [k, v] of Object.entries(params)) u.searchParams.set(k, v);
      res = await this.fetchFn(u.toString(), { headers });
    } else {
      headers["Content-Type"] = "application/x-www-form-urlencoded";
      res = await this.fetchFn(u.toString(), { method: "POST", headers, body: body.toString() });
    }
    const text = await res.text();
    let json: any = null;
    try { json = JSON.parse(text); } catch { /* 空でも可 */ }
    if (!res.ok || json?.error) {
      const msg = json?.error?.message ?? `HTTP ${res.status}`;
      const status = res.ok ? 400 : res.status;
      throw new ApiError(msg.slice(0, 300), status, status >= 500);
    }
    return json;
  }

  me(): Promise<{ id: string; username: string }> {
    return this.call("/me", { fields: "id,username" });
  }

  async keywordSearch(q: string): Promise<any[]> {
    const j = await this.call("/keyword_search", {
      q, search_type: "RECENT", fields: "id,text,media_type,permalink,timestamp,username", limit: "25",
    });
    return Array.isArray(j?.data) ? j.data : [];
  }

  // 返信：コンテナ作成 → 少し待つ → 公開
  async reply(replyToId: string, text: string): Promise<string> {
    const c = await this.call("/me/threads", { media_type: "TEXT", text, reply_to_id: replyToId }, "POST");
    if (!c?.id) throw new ApiError("コンテナIDが返ってこない", 500, true);
    await this.sleep(8000);
    const p = await this.call("/me/threads_publish", { creation_id: c.id }, "POST");
    if (!p?.id) throw new ApiError("公開IDが返ってこない", 500, false);
    return String(p.id);
  }

  // 長期トークンの更新（60日有効）
  async refresh(): Promise<{ access_token: string; expires_in: number }> {
    return this.call("https://graph.threads.net/refresh_access_token", { grant_type: "th_refresh_token", access_token: this.token });
  }
}
