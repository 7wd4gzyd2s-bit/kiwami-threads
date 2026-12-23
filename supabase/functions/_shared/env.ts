// 本番（Supabase Edge Functions / Deno）用の接続部分
import { createClient } from "npm:@supabase/supabase-js@2";
import type { Db } from "./pipeline.ts";
import { ThreadsClient } from "./threads.ts";
import { ClaudeClient } from "./claude.ts";

// 新しい secret キー（sb_secret_…）を優先し、なければ従来の service_role キーを使う
export function serverKey(): string {
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") ?? "{}");
    if (keys?.default) return keys.default;
  } catch { /* 従来キーへ */ }
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
}

export function serviceClient() {
  return createClient(Deno.env.get("SUPABASE_URL")!, serverKey(), { auth: { persistSession: false } });
}

export function makeDb(sb = serviceClient()): Db {
  return {
    async rpc(fn, args = {}) {
      const { data, error } = await sb.rpc(fn, args);
      if (error) throw new Error(`${fn}: ${error.message}`);
      return data;
    },
    async settings() {
      const { data, error } = await sb.from("settings").select("*").eq("id", 1).single();
      if (error) throw new Error("settings: " + error.message);
      return data;
    },
  };
}

export function makeDeps(db: Db) {
  return {
    db,
    threads: (t: string) => new ThreadsClient(t, fetch),
    claude: new ClaudeClient(Deno.env.get("ANTHROPIC_API_KEY")!, fetch),
    models: {
      judge: Deno.env.get("CLAUDE_JUDGE_MODEL") ?? "claude-haiku-5-5",
      reply: Deno.env.get("CLAUDE_REPLY_MODEL") ?? "claude-sonnet-5-5",
    },
    now: () => new Date(),
  };
}

export function safeEqual(a: string, b: string): boolean {
  if (!a || !b || a.length !== b.length) return false;
  let x = 0;
  for (let i = 0; i < a.length; i++) x |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return x === 0;
}

export async function hmac(key: string, msg: string): Promise<string> {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(msg));
  return btoa(String.fromCharCode(...new Uint8Array(sig))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

// Threads の公式認可画面のURL（管理者だけが作れる。15分有効の署名つき）
export async function threadsConnectUrl(): Promise<string> {
  const ts = String(Date.now());
  const u = new URL("https://threads.net/oauth/authorize");
  u.searchParams.set("client_id", Deno.env.get("THREADS_APP_ID") ?? "");
  u.searchParams.set("redirect_uri", Deno.env.get("SUPABASE_URL") + "/functions/v1/oauth");
  u.searchParams.set("scope", "threads_basic,threads_content_publish,threads_keyword_search,threads_manage_replies");
  u.searchParams.set("response_type", "code");
  u.searchParams.set("state", ts + "." + (await hmac(Deno.env.get("CRON_SECRET") ?? "", ts)));
  return u.toString();
}
