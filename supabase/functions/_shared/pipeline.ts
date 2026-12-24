// 1回分の処理：トークン更新 → 検索 → 事前フィルタ → AI判定 → 返信下書き → 送信（最大1件）
import { prefilter, JUDGE_SYSTEM, buildJudgeUser, parseJudgement, buildReplySystem, buildReplyUser, parseAndValidateReply, type Post } from "./core.ts";
import { ApiError, type ThreadsClient } from "./threads.ts";
import type { ClaudeClient } from "./claude.ts";

export interface Db {
  rpc(fn: string, args?: Record<string, unknown>): Promise<any>;
  settings(): Promise<any>;
}

export type Deps = {
  db: Db;
  threads: (token: string) => ThreadsClient;
  claude: ClaudeClient;
  models: { judge: string; reply: string };
  now: () => Date;
};

export type RunReport = { stopped?: string; searched: number; found: number; prefiltered: number; judged: number; drafted: number; send: string; errors: string[] };

export async function runPipeline(d: Deps, opts: { sendOnly?: boolean; force?: boolean } = {}): Promise<RunReport> {
  const rep: RunReport = { searched: 0, found: 0, prefiltered: 0, judged: 0, drafted: 0, send: "", errors: [] };
  const err = async (source: string, e: unknown) => {
    const m = e instanceof Error ? e.message : String(e);
    rep.errors.push(`${source}: ${m}`);
    await d.db.rpc("log_error", { p_source: source, p_message: m.slice(0, 500) }).catch(() => {});
  };

  let s = await d.db.settings();
  if (s.emergency_stop) { rep.stopped = "緊急停止中"; return rep; }

  // トークン
  const tokRows = await d.db.rpc("get_threads_token");
  const tok = Array.isArray(tokRows) ? tokRows[0] : tokRows;
  if (!tok?.access_token) { rep.stopped = "Threadsのトークンが未登録"; await err("token", "Threadsのトークンが未登録"); return rep; }
  let token: string = tok.access_token;
  const expiresAt = tok.expires_at ? new Date(tok.expires_at) : null;
  if (expiresAt && expiresAt.getTime() - d.now().getTime() < 10 * 86400000) {
    try {
      const r = await d.threads(token).refresh();
      token = r.access_token;
      await d.db.rpc("set_threads_token", { p_token: token, p_expires_at: new Date(d.now().getTime() + r.expires_in * 1000).toISOString() });
    } catch (e) { await err("token", e); }
  }
  const api = d.threads(token);

  let own = "";
  try {
    own = (await api.me()).username ?? "";
    if (own && own !== s.own_username) await d.db.rpc("set_own_username", { p_username: own });
  }
  catch (e) {
    await err("me", e);
    if (e instanceof ApiError && (e.status === 401 || e.status === 403)) { rep.stopped = "トークンが無効"; return rep; }
  }

  if (!opts.sendOnly) {
    // 検索
    const due: string[] = await d.db.rpc("keywords_due", { p_force: !!opts.force });
    for (const kw of due ?? []) {
      try {
        const results = await api.keywordSearch(kw);
        rep.searched++;
        rep.found += await d.db.rpc("save_search", { p_keyword: kw, p_posts: results, p_error: null });
        // 権限の確認：他人の投稿が検索結果に出れば threads_keyword_search が有効
        if (!s.permission_verified && own && results.some((r: any) => r.username && r.username.toLowerCase() !== own.toLowerCase())) {
          await d.db.rpc("set_permission_verified", { p_ok: true });
          s = await d.db.settings();
        }
      } catch (e) {
        rep.searched++;
        await d.db.rpc("save_search", { p_keyword: kw, p_posts: [], p_error: e instanceof Error ? e.message.slice(0, 300) : String(e) });
        await err("search", e);
        if (e instanceof ApiError && (e.status === 429 || e.status === 401 || e.status === 403)) break;
      }
    }

    // AI の呼び出しに失敗して保留になった投稿は、もう一度判定する
    await d.db.rpc("requeue_failed_judgements").catch((e) => err("requeue", e));

    // 事前フィルタと AI 判定（1回あたりの上限つき）
    const posts: Post[] = await d.db.rpc("take_new_posts", { p_limit: s.max_judgements_per_run * 3 });
    let judgedThisRun = 0;
    for (const p of posts ?? []) {
      const isOwn = !!own && (p.username ?? "").toLowerCase() === own.toLowerCase();
      // 審査用デモモード：自分の投稿だけを処理する（他人の投稿は判定しない）
      const why = s.review_demo
        ? (!isOwn ? "審査用デモモード中（自分の投稿のみ処理）" : !(p.text ?? "").trim() ? "本文なし"
           : (Date.now() - new Date(p.posted_at ?? 0).getTime()) / 3600000 > s.max_post_age_hours ? "古い投稿" : null)
        : prefilter(p, { ownUsername: own, maxAgeHours: s.max_post_age_hours, now: d.now() });
      if (why) { rep.prefiltered++; await d.db.rpc("mark_prefiltered", { p_post_id: p.id, p_reason: why }); continue; }
      if (judgedThisRun >= s.max_judgements_per_run) { await d.db.rpc("mark_prefiltered", { p_post_id: p.id, p_reason: "今回の判定枠を超えたため見送り" }); continue; }
      try {
        const raw = await d.claude.complete(d.models.judge, JUDGE_SYSTEM, buildJudgeUser(p), 200);
        const j = parseJudgement(raw, p.text ?? "");
        await d.db.rpc("save_judgement", { p_post_id: p.id, p_verdict: j.verdict, p_confidence: j.confidence, p_reason: j.reason, p_model: d.models.judge });
        rep.judged++; judgedThisRun++;
      } catch (e) {
        await d.db.rpc("save_judgement", { p_post_id: p.id, p_verdict: "hold", p_confidence: 0, p_reason: "判定エラー", p_model: d.models.judge });
        await err("judge", e);
      }
    }

    // 返信の下書き（今日の残り枠ぶんだけ）
    const cap: number = await d.db.rpc("draft_capacity");
    if (cap > 0) {
      const cands: any[] = await d.db.rpc("reply_candidates", { p_limit: cap, p_own_username: own });
      const recent: string[] = await d.db.rpc("recent_reply_texts", { p_limit: 50 });
      for (const c of cands ?? []) {
        try {
          const raw = await d.claude.complete(d.models.reply, buildReplySystem(s.club_profile), buildReplyUser({ id: c.post_id, threads_post_id: "", username: s.review_demo ? "guest" : c.username, text: c.text, posted_at: c.posted_at }, recent), 400);
          const v = parseAndValidateReply(raw, recent);
          if (!v.ok) { await d.db.rpc("log_error", { p_source: "draft", p_message: "下書きを見送り：" + v.reason, p_detail: "post_id=" + c.post_id }); continue; }
          const id = await d.db.rpc("save_draft", { p_post_id: c.post_id, p_text: v.text });
          if (id) { rep.drafted++; recent.unshift(v.text); }
        } catch (e) { await err("draft", e); }
      }
    }
  }

  if (d.now().getUTCHours() === 18) await d.db.rpc("cleanup_old").catch((e) => err("cleanup", e)); // 毎日3時ごろ

  // 送信（1回の実行で最大1件。連続投稿しない）
  const claim = await d.db.rpc("claim_send");
  if (claim?.blocked) { rep.send = "送信なし：" + claim.blocked; return rep; }
  try {
    const id = await api.reply(claim.reply_to, claim.text);
    await d.db.rpc("finish_send", { p_reply_id: claim.reply_id, p_ok: true, p_threads_reply_id: id, p_error: null, p_http_status: 200 });
    rep.send = "送信成功";
  } catch (e) {
    const status = e instanceof ApiError ? e.status : 500;
    await d.db.rpc("finish_send", { p_reply_id: claim.reply_id, p_ok: false, p_threads_reply_id: null, p_error: e instanceof Error ? e.message : String(e), p_http_status: status });
    rep.send = "送信失敗";
    rep.errors.push("send: " + (e instanceof Error ? e.message : String(e)));
  }
  return rep;
}
