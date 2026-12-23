// Threads アカウントとの連携（公式の認可画面 → トークン保存）と、Meta から呼ばれるアンインストール・削除の受け口
import { makeDb, safeEqual, hmac } from "../_shared/env.ts";

const APP_ID = Deno.env.get("THREADS_APP_ID") ?? "";
const APP_SECRET = Deno.env.get("THREADS_APP_SECRET") ?? "";
const SECRET = Deno.env.get("CRON_SECRET") ?? "";
const REDIRECT = () => Deno.env.get("SUPABASE_URL") + "/functions/v1/oauth";

const page = (title: string, msg: string) => new Response(
  `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${title}</title>
<body style="background:#0b0b0c;color:#ecebe6;font-family:-apple-system,sans-serif;text-align:center;padding:60px 20px"><h2 style="color:#f3dca0">${title}</h2><p>${msg}</p><p>この画面を閉じて管理画面に戻ってください。</p></body>`,
  { headers: { "content-type": "text/html; charset=utf-8" } });

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const db = makeDb();

  // Meta からの通知（アンインストール／データ削除）。署名を確認する
  if (req.method === "POST") {
    const form = await req.formData().catch(() => null);
    const sr = String(form?.get("signed_request") ?? "");
    const [sig, payload] = sr.split(".");
    if (!sig || !payload || !safeEqual(sig, await hmac(APP_SECRET, payload))) return new Response("bad signature", { status: 400 });
    await db.rpc("set_threads_token", { p_token: "revoked", p_expires_at: new Date().toISOString() });
    await db.rpc("admin_emergency", { p_stop: true });
    const code = crypto.randomUUID();
    if (url.searchParams.get("event") === "delete") {
      return Response.json({ url: Deno.env.get("PRIVACY_URL") ?? "", confirmation_code: code });
    }
    return new Response("ok");
  }

  // 認可画面から戻ってきたとき
  const code = url.searchParams.get("code");
  const state = url.searchParams.get("state") ?? "";
  const [ts, s] = state.split(".");
  if (!code || !ts || !s || !safeEqual(s, await hmac(SECRET, ts)) || Date.now() - Number(ts) > 15 * 60000) {
    return page("連携できませんでした", "リンクの期限が切れたか、正しくない手順です。管理画面からもう一度お試しください。");
  }
  try {
    const r1 = await fetch("https://graph.threads.net/oauth/access_token", {
      method: "POST",
      headers: { "content-type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ client_id: APP_ID, client_secret: APP_SECRET, grant_type: "authorization_code", redirect_uri: REDIRECT(), code }),
    });
    const j1 = await r1.json();
    if (!r1.ok || !j1.access_token) throw new Error(j1?.error?.message ?? "short token");
    const u = new URL("https://graph.threads.net/access_token");
    u.searchParams.set("grant_type", "th_exchange_token");
    u.searchParams.set("client_secret", APP_SECRET);
    u.searchParams.set("access_token", j1.access_token);
    const r2 = await fetch(u);
    const j2 = await r2.json();
    if (!r2.ok || !j2.access_token) throw new Error(j2?.error?.message ?? "long token");
    await db.rpc("set_threads_token", { p_token: j2.access_token, p_expires_at: new Date(Date.now() + (j2.expires_in ?? 5184000) * 1000).toISOString() });
    return page("Threads と連携しました", "トークンを安全に保存しました（60日ごとに自動更新されます）。");
  } catch (e) {
    await db.rpc("log_error", { p_source: "oauth", p_message: e instanceof Error ? e.message : String(e) }).catch(() => {});
    return page("連携できませんでした", "時間をおいてもう一度お試しください。");
  }
});

