// 管理画面の操作（ログインした管理者だけが呼べる）
import type { Db } from "./pipeline.ts";
import { parseAndValidateReply } from "./core.ts";

const SETTING_KEYS = ["auto_reply_enabled", "mode", "search_enabled", "max_replies_per_day", "min_interval_minutes", "active_start_hour", "active_end_hour", "min_confidence", "max_post_age_hours", "user_cooldown_days", "search_interval_minutes", "review_demo"];

export async function handleAdmin(db: Db, body: any, runNow: () => Promise<unknown>): Promise<{ status: number; body: unknown }> {
  const a = String(body?.action ?? "");
  switch (a) {
    case "overview":
      return { status: 200, body: await db.rpc("admin_overview") };
    case "update_settings": {
      const p: Record<string, unknown> = {};
      for (const k of SETTING_KEYS) if (body.settings && k in body.settings) p[k] = body.settings[k];
      if (p.mode && !["approval", "auto"].includes(String(p.mode))) return { status: 400, body: { error: "mode が不正" } };
      await db.rpc("admin_update_settings", { p });
      return { status: 200, body: { ok: true } };
    }
    case "emergency_stop":
      await db.rpc("admin_emergency", { p_stop: true });
      return { status: 200, body: { ok: true } };
    case "resume":
      await db.rpc("admin_emergency", { p_stop: false });
      return { status: 200, body: { ok: true } };
    case "keyword": {
      const kw = String(body.keyword ?? "").trim();
      if (body.op === "add" && (kw.length < 1 || kw.length > 50)) return { status: 400, body: { error: "キーワードは1〜50文字" } };
      await db.rpc("admin_keyword", { p_action: String(body.op), p_keyword: kw || null, p_id: body.id ?? null });
      return { status: 200, body: { ok: true } };
    }
    case "review": {
      let text: string | null = null;
      if (body.op === "approve" && typeof body.text === "string" && body.text.trim()) {
        const v = parseAndValidateReply(JSON.stringify({ reply: body.text }), []);
        if (!v.ok) return { status: 400, body: { error: "この文は送れません：" + v.reason } };
        text = v.text;
      }
      const r = await db.rpc("admin_review", { p_reply_id: Number(body.id), p_action: String(body.op), p_text: text });
      return r === "ok" ? { status: 200, body: { ok: true } } : { status: 400, body: { error: r } };
    }
    case "run_now":
      return { status: 200, body: await runNow() };
    default:
      return { status: 400, body: { error: "不明な操作" } };
  }
}
