// 管理画面のAPI。ログイン（メールのマジックリンク）した管理者だけが使える。
import { createClient } from "npm:@supabase/supabase-js@2";
import { handleAdmin } from "../_shared/admin.ts";
import { runPipeline } from "../_shared/pipeline.ts";
import { makeDb, makeDeps, serviceClient, threadsConnectUrl } from "../_shared/env.ts";

const ORIGIN = Deno.env.get("ADMIN_ORIGIN") ?? "*"; // 管理画面のURL（例 https://<ユーザー名>.github.io）
const cors = {
  "Access-Control-Allow-Origin": ORIGIN,
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method !== "POST") return new Response("method", { status: 405, headers: cors });

  const jwt = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
  const anon = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, { auth: { persistSession: false } });
  const { data: u } = await anon.auth.getUser(jwt);
  const email = u?.user?.email?.toLowerCase();
  const sb = serviceClient();
  const ok = email ? (await sb.from("admins").select("email").eq("email", email).maybeSingle()).data : null;
  if (!ok) return Response.json({ error: "管理者としてログインしてください" }, { status: 401, headers: cors });

  const db = makeDb(sb);
  try {
    const body = await req.json().catch(() => ({}));
    if (body?.action === "threads_connect") return Response.json({ url: await threadsConnectUrl() }, { headers: cors });
    const r = await handleAdmin(db, body, () => runPipeline(makeDeps(db)));
    return Response.json(r.body, { status: r.status, headers: cors });
  } catch (e) {
    const m = e instanceof Error ? e.message : String(e);
    await db.rpc("log_error", { p_source: "admin", p_message: m }).catch(() => {});
    return Response.json({ error: "処理に失敗しました" }, { status: 500, headers: cors });
  }
});
