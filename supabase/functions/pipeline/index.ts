// 定期実行の入口（pg_cron から1時間ごとに呼ばれる）。合言葉ヘッダーがないと動かない。
import { runPipeline } from "../_shared/pipeline.ts";
import { makeDb, makeDeps } from "../_shared/env.ts";

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("forbidden", { status: 403 });
  const db = makeDb();
  // 合言葉は Vault に保存された値と照合する
  const ok = await db.rpc("check_cron_secret", { p_secret: req.headers.get("x-cron-secret") ?? "" }).catch(() => false);
  if (ok !== true) return new Response("forbidden", { status: 403 });
  try {
    const report = await runPipeline(makeDeps(db));
    return Response.json(report);
  } catch (e) {
    await db.rpc("log_error", { p_source: "pipeline", p_message: e instanceof Error ? e.message : String(e) }).catch(() => {});
    return new Response("error", { status: 500 });
  }
});
