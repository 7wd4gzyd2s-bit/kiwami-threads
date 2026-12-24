-- 審査用デモモード：Meta の審査用の録画のため、自分の投稿だけを処理・返信できるようにする
alter table public.settings add column if not exists review_demo boolean not null default false;
alter table public.settings add column if not exists own_username text;

create or replace function public.set_own_username(p_username text)
returns void language sql security definer set search_path = '' as $$
  update public.settings set own_username = nullif(btrim(p_username), '') where id = 1 and own_username is distinct from nullif(btrim(p_username), '');
$$;

create or replace function public.reply_candidates(p_limit int, p_own_username text)
returns table (post_id bigint, username text, text text, posted_at timestamptz, confidence numeric)
language sql security definer set search_path = '' as $$
  with s as (select * from public.settings where id = 1)
  select p.id, p.username, p.text, p.posted_at, j.confidence
  from public.posts p join public.judgements j on j.post_id = p.id, s
  where j.verdict = 'target' and j.confidence >= s.min_confidence
    and p.posted_at >= now() - make_interval(hours => s.max_post_age_hours)
    -- 通常は自分の投稿を除外。審査用デモモードでは自分の投稿だけを対象にする
    and case when s.review_demo then lower(coalesce(p.username,'')) = lower(coalesce(p_own_username,'-'))
             else lower(coalesce(p.username,'')) <> lower(coalesce(p_own_username,'')) end
    and not exists (select 1 from public.replies r where r.post_id = p.id)
    and not exists (select 1 from public.contacted_users c where c.username = p.username
                    and c.last_replied_at >= now() - make_interval(days => s.user_cooldown_days))
    and not exists (select 1 from public.replies r2 join public.posts p2 on p2.id = r2.post_id
                    where p2.username = p.username and r2.status in ('draft','approved','sending'))
  order by j.confidence desc, p.posted_at desc
  limit p_limit
$$;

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
  -- 権限確認前は送らない。ただし審査用デモモードでは自分の投稿への返信だけ許可（Threads が認めている操作）
  if not s.permission_verified and not s.review_demo then return jsonb_build_object('blocked','API権限が未確認'); end if;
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
    and (s.permission_verified or lower(coalesce(p.username,'')) = lower(coalesce(s.own_username,'-')))
    and (not s.review_demo or lower(coalesce(p.username,'')) = lower(coalesce(s.own_username,'-')))
    and p.posted_at >= now() - make_interval(hours => s.max_post_age_hours * 2)
    and not exists (select 1 from public.contacted_users c where c.username = p.username
                    and c.last_replied_at >= now() - make_interval(days => s.user_cooldown_days))
  order by r0.approved_at nulls last, r0.id limit 1 for update of r0 skip locked;
  if not found then return jsonb_build_object('blocked','送る返信がない'); end if;
  update public.replies set status = 'sending', attempts = attempts + 1, approved_at = now() where id = r.id;
  return jsonb_build_object('reply_id', r.id, 'text', r.draft_text, 'reply_to', r.threads_post_id, 'username', r.username, 'attempt', r.attempts + 1);
end $$;

create or replace function public.admin_update_settings(p jsonb)
returns void language plpgsql security definer set search_path = '' as $$
begin
  update public.settings set
    auto_reply_enabled = coalesce((p->>'auto_reply_enabled')::boolean, auto_reply_enabled),
    mode = coalesce(p->>'mode', mode),
    search_enabled = coalesce((p->>'search_enabled')::boolean, search_enabled),
    max_replies_per_day = coalesce((p->>'max_replies_per_day')::int, max_replies_per_day),
    min_interval_minutes = coalesce((p->>'min_interval_minutes')::int, min_interval_minutes),
    active_start_hour = coalesce((p->>'active_start_hour')::int, active_start_hour),
    active_end_hour = coalesce((p->>'active_end_hour')::int, active_end_hour),
    min_confidence = coalesce((p->>'min_confidence')::numeric, min_confidence),
    max_post_age_hours = coalesce((p->>'max_post_age_hours')::int, max_post_age_hours),
    user_cooldown_days = coalesce((p->>'user_cooldown_days')::int, user_cooldown_days),
    search_interval_minutes = coalesce((p->>'search_interval_minutes')::int, search_interval_minutes),
    review_demo = coalesce((p->>'review_demo')::boolean, review_demo),
    paused_reason = case when (p->>'auto_reply_enabled')::boolean then null else paused_reason end,
    updated_at = now()
  where id = 1;
  -- permission_verified と emergency_stop はここでは変えられない
end $$;

do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('set_own_username','reply_candidates','claim_send','admin_update_settings')
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
