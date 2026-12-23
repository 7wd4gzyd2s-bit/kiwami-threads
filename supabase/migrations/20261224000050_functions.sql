-- 処理用の関数。すべてサーバー（service_role）専用。
-- 送信の可否判定（停止・権限・時間帯・回数・間隔・失敗回数）はここで一括して行い、同時実行でも二重送信しない。

create or replace function public.jst_today_start() returns timestamptz
language sql stable set search_path = '' as $$
  select (date_trunc('day', now() at time zone 'Asia/Tokyo') at time zone 'Asia/Tokyo')
$$;

create or replace function public.log_error(p_source text, p_message text, p_detail text default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.error_logs (source, message, detail) values (left(p_source,50), left(p_message,500), left(p_detail,4000));
$$;

-- 検索結果の保存。新規件数を返す（同じ投稿IDは無視）
create or replace function public.save_search(p_keyword text, p_posts jsonb, p_error text default null)
returns int language plpgsql security definer set search_path = '' as $$
declare n int := 0;
begin
  with ins as (
    insert into public.posts (threads_post_id, username, text, permalink, posted_at, keyword)
    select x->>'id', x->>'username', left(x->>'text', 3000), x->>'permalink', (x->>'timestamp')::timestamptz, p_keyword
    from jsonb_array_elements(coalesce(p_posts, '[]'::jsonb)) x
    where coalesce(x->>'id','') <> ''
    on conflict (threads_post_id) do nothing
    returning 1
  ) select count(*) into n from ins;
  insert into public.search_runs (keyword, result_count, new_count, error)
  values (p_keyword, coalesce(jsonb_array_length(p_posts),0), n, p_error);
  update public.keywords set last_searched_at = now() where keyword = p_keyword;
  return n;
end $$;

-- 今回検索すべきキーワード（間隔と1日の上限を守る）
create or replace function public.keywords_due()
returns setof text language sql security definer set search_path = '' as $$
  with s as (select * from public.settings where id = 1),
       used as (select count(*) c from public.search_runs where started_at >= public.jst_today_start())
  select k.keyword from public.keywords k, s, used
  where k.enabled and s.search_enabled and not s.emergency_stop
    and (k.last_searched_at is null or k.last_searched_at <= now() - make_interval(mins => s.search_interval_minutes - 5))
  order by k.last_searched_at nulls first
  limit greatest(0, (select max_searches_per_day from s) - (select c from used))
$$;

-- 未判定の投稿を取り出す（取り出したものは queued にして二重処理を防ぐ）
create or replace function public.take_new_posts(p_limit int)
returns setof public.posts language sql security definer set search_path = '' as $$
  update public.posts p set status = 'queued'
  where p.id in (select id from public.posts where status = 'new' order by found_at limit p_limit for update skip locked)
  returning p.*
$$;

create or replace function public.mark_prefiltered(p_post_id bigint, p_reason text)
returns void language sql security definer set search_path = '' as $$
  update public.posts set status = 'prefiltered_out', prefilter_reason = left(p_reason,200) where id = p_post_id;
$$;

create or replace function public.save_judgement(p_post_id bigint, p_verdict text, p_confidence numeric, p_reason text, p_model text)
returns void language sql security definer set search_path = '' as $$
  insert into public.judgements (post_id, verdict, confidence, reason, model)
  values (p_post_id, p_verdict, round(least(1, greatest(0, p_confidence)), 2), left(p_reason, 500), p_model)
  on conflict (post_id) do nothing;
  update public.posts set status = 'judged' where id = p_post_id;
$$;

-- 返信を書く候補：対象判定・確信度以上・まだ返信なし・新しい投稿・最近返信した相手を除く
create or replace function public.reply_candidates(p_limit int, p_own_username text)
returns table (post_id bigint, username text, text text, posted_at timestamptz, confidence numeric)
language sql security definer set search_path = '' as $$
  with s as (select * from public.settings where id = 1)
  select p.id, p.username, p.text, p.posted_at, j.confidence
  from public.posts p join public.judgements j on j.post_id = p.id, s
  where j.verdict = 'target' and j.confidence >= s.min_confidence
    and p.posted_at >= now() - make_interval(hours => s.max_post_age_hours)
    and lower(coalesce(p.username,'')) <> lower(coalesce(p_own_username,''))
    and not exists (select 1 from public.replies r where r.post_id = p.id)
    and not exists (select 1 from public.contacted_users c where c.username = p.username
                    and c.last_replied_at >= now() - make_interval(days => s.user_cooldown_days))
    and not exists (select 1 from public.replies r2 join public.posts p2 on p2.id = r2.post_id
                    where p2.username = p.username and r2.status in ('draft','approved','sending'))
  order by j.confidence desc, p.posted_at desc
  limit p_limit
$$;

-- 下書きを何件まで作ってよいか（今日の残り枠 − 待機中）
create or replace function public.draft_capacity()
returns int language sql security definer set search_path = '' as $$
  with s as (select * from public.settings where id = 1)
  select greatest(0, s.max_replies_per_day
    - (select count(*) from public.replies where status = 'sent' and sent_at >= public.jst_today_start())
    - (select count(*) from public.replies where status in ('draft','approved','sending')))::int
  from s
$$;

create or replace function public.save_draft(p_post_id bigint, p_text text)
returns bigint language sql security definer set search_path = '' as $$
  insert into public.replies (post_id, draft_text, status, approved_at)
  select p_post_id, p_text,
         case when s.mode = 'auto' then 'approved' else 'draft' end,
         case when s.mode = 'auto' then now() end
  from public.settings s where s.id = 1
  on conflict (post_id) do nothing
  returning id
$$;

create or replace function public.recent_reply_texts(p_limit int)
returns setof text language sql security definer set search_path = '' as $$
  select draft_text from public.replies order by created_at desc limit p_limit
$$;

-- 送信の権利を1件だけ取る。送れない場合は理由を返す。
create or replace function public.claim_send()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.settings; h int; sent_today int; fails_today int; last_sent timestamptz; r record;
begin
  perform pg_advisory_xact_lock(424242);
  -- 15分以上「送信中」のままのものは結果不明として失敗扱い（二重送信を避けるため再送しない）
  update public.replies set status = 'failed', error = '送信結果が不明のため再送しない'
   where status = 'sending' and approved_at < now() - interval '15 minutes';
  select * into s from public.settings where id = 1 for update;
  if s.emergency_stop then return jsonb_build_object('blocked','緊急停止中'); end if;
  if not s.auto_reply_enabled then return jsonb_build_object('blocked','自動返信OFF'); end if;
  if not s.permission_verified then return jsonb_build_object('blocked','API権限が未確認'); end if;
  h := extract(hour from now() at time zone 'Asia/Tokyo');
  if h < s.active_start_hour or h >= s.active_end_hour then return jsonb_build_object('blocked','返信時間外'); end if;
  select count(*) into sent_today from public.replies where status = 'sent' and sent_at >= public.jst_today_start();
  if sent_today >= s.max_replies_per_day then return jsonb_build_object('blocked','今日の上限に達した'); end if;
  select count(*) into fails_today from public.error_logs where source = 'send' and created_at >= public.jst_today_start();
  if fails_today >= s.max_failures_per_day then
    update public.settings set auto_reply_enabled = false, paused_reason = '送信失敗が続いたため自動停止', updated_at = now() where id = 1;
    return jsonb_build_object('blocked','失敗が続いたため自動停止');
  end if;
  select max(sent_at) into last_sent from public.replies where status = 'sent';
  if last_sent is not null and last_sent > now() - make_interval(mins => s.min_interval_minutes) then
    return jsonb_build_object('blocked','前回の返信から間隔が足りない');
  end if;
  if exists (select 1 from public.replies where status = 'sending' and approved_at > now() - interval '15 minutes') then
    return jsonb_build_object('blocked','送信処理中のものがある');
  end if;
  select r0.id, r0.draft_text, r0.attempts, p.threads_post_id, p.username, p.posted_at into r
  from public.replies r0 join public.posts p on p.id = r0.post_id
  where r0.status = 'approved'
    and p.posted_at >= now() - make_interval(hours => s.max_post_age_hours * 2)
    and not exists (select 1 from public.contacted_users c where c.username = p.username
                    and c.last_replied_at >= now() - make_interval(days => s.user_cooldown_days))
  order by r0.approved_at nulls last, r0.id limit 1 for update of r0 skip locked;
  if not found then return jsonb_build_object('blocked','送る返信がない'); end if;
  update public.replies set status = 'sending', attempts = attempts + 1, approved_at = now() where id = r.id;
  return jsonb_build_object('reply_id', r.id, 'text', r.draft_text, 'reply_to', r.threads_post_id, 'username', r.username, 'attempt', r.attempts + 1);
end $$;

-- 送信結果の記録。429/403 は自動返信を止める。一時的なエラーは最大2回まで再試行（次の回）
create or replace function public.finish_send(p_reply_id bigint, p_ok boolean, p_threads_reply_id text, p_error text, p_http_status int)
returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  select r0.*, p.username into r from public.replies r0 join public.posts p on p.id = r0.post_id where r0.id = p_reply_id for update of r0;
  if p_ok then
    update public.replies set status = 'sent', sent_at = now(), threads_reply_id = p_threads_reply_id, error = null where id = p_reply_id;
    insert into public.contacted_users (username, last_replied_at) values (r.username, now())
      on conflict (username) do update set last_replied_at = now();
    return;
  end if;
  perform public.log_error('send', coalesce(p_error,'送信失敗'), 'reply_id=' || p_reply_id || ' http=' || coalesce(p_http_status::text,'-'));
  if p_http_status in (401, 403, 429) then
    update public.settings set auto_reply_enabled = false,
      paused_reason = case p_http_status when 429 then 'APIの回数制限に当たったため自動停止'
                                         when 401 then 'トークンが無効なため自動停止'
                                         else 'APIに拒否されたため自動停止' end,
      updated_at = now() where id = 1;
  end if;
  if r.attempts < 3 and coalesce(p_http_status, 500) >= 500 then
    update public.replies set status = 'approved', error = left(p_error,500) where id = p_reply_id;
  else
    update public.replies set status = 'failed', error = left(p_error,500) where id = p_reply_id;
  end if;
end $$;

create or replace function public.set_permission_verified(p_ok boolean)
returns void language sql security definer set search_path = '' as $$
  update public.settings set permission_verified = p_ok, updated_at = now() where id = 1;
$$;

-- 権限：すべて service_role のみ
do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('log_error','save_search','keywords_due','take_new_posts','mark_prefiltered',
             'save_judgement','reply_candidates','draft_capacity','save_draft','recent_reply_texts','claim_send','finish_send','set_permission_verified','jst_today_start')
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;

-- 古いデータの削除（プライバシーポリシーどおり90日で消す。返信した記録は1年残す）
create or replace function public.cleanup_old()
returns void language sql security definer set search_path = '' as $$
  delete from public.posts p where p.found_at < now() - interval '90 days'
    and not exists (select 1 from public.replies r where r.post_id = p.id and r.sent_at > now() - interval '365 days');
  delete from public.search_runs where started_at < now() - interval '90 days';
  delete from public.error_logs where created_at < now() - interval '90 days';
  delete from public.contacted_users where last_replied_at < now() - interval '365 days';
$$;
revoke execute on function public.cleanup_old() from public, anon, authenticated;
grant execute on function public.cleanup_old() to service_role;
