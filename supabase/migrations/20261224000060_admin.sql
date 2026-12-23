-- 管理画面の操作（admin 関数から service_role で呼ぶ。管理者かどうかは admin 関数で確認済み）

create or replace function public.admin_overview()
returns jsonb language sql security definer set search_path = '' as $$
  select jsonb_build_object(
    'stats', (select public.today_stats()),
    'token', (select jsonb_build_object('expires_at', t.expires_at, 'valid', t.access_token <> 'revoked' and (t.expires_at is null or t.expires_at > now())) from private.threads_token t where t.id = 1),
    'settings', (select to_jsonb(s) from public.settings s where id = 1),
    'keywords', (select coalesce(jsonb_agg(to_jsonb(k) order by k.id), '[]') from public.keywords k),
    'drafts', (select coalesce(jsonb_agg(x order by x->>'created_at'), '[]') from (
        select jsonb_build_object('id', r.id, 'text', r.draft_text, 'status', r.status, 'created_at', r.created_at,
          'post_text', p.text, 'username', p.username, 'permalink', p.permalink, 'posted_at', p.posted_at,
          'confidence', j.confidence, 'reason', j.reason) x
        from public.replies r join public.posts p on p.id = r.post_id left join public.judgements j on j.post_id = p.id
        where r.status in ('draft','approved') ) d),
    'replies', (select coalesce(jsonb_agg(x), '[]') from (
        select jsonb_build_object('id', r.id, 'text', r.draft_text, 'status', r.status, 'error', r.error, 'sent_at', r.sent_at,
          'created_at', r.created_at, 'username', p.username, 'post_text', p.text, 'permalink', p.permalink) x
        from public.replies r join public.posts p on p.id = r.post_id
        where r.status in ('sent','failed','skipped','sending') order by coalesce(r.sent_at, r.created_at) desc limit 50) d),
    'judgements', (select coalesce(jsonb_agg(x), '[]') from (
        select jsonb_build_object('verdict', j.verdict, 'confidence', j.confidence, 'reason', j.reason, 'created_at', j.created_at,
          'username', p.username, 'post_text', left(p.text, 200), 'permalink', p.permalink) x
        from public.judgements j join public.posts p on p.id = j.post_id order by j.created_at desc limit 60) d),
    'errors', (select coalesce(jsonb_agg(x), '[]') from (
        select jsonb_build_object('source', e.source, 'message', e.message, 'detail', e.detail, 'created_at', e.created_at) x
        from public.error_logs e order by e.created_at desc limit 40) d)
  )
$$;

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
    paused_reason = case when (p->>'auto_reply_enabled')::boolean then null else paused_reason end,
    updated_at = now()
  where id = 1;
  -- permission_verified と emergency_stop はここでは変えられない
end $$;

create or replace function public.admin_emergency(p_stop boolean)
returns void language sql security definer set search_path = '' as $$
  update public.settings set
    emergency_stop = p_stop,
    auto_reply_enabled = case when p_stop then false else auto_reply_enabled end,
    paused_reason = case when p_stop then '緊急停止ボタンで停止' else null end,
    updated_at = now()
  where id = 1;
$$;

create or replace function public.admin_keyword(p_action text, p_keyword text, p_id bigint)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if p_action = 'add' then
    insert into public.keywords (keyword) values (btrim(p_keyword)) on conflict (keyword) do update set enabled = true;
  elsif p_action = 'toggle' then
    update public.keywords set enabled = not enabled where id = p_id;
  elsif p_action = 'delete' then
    delete from public.keywords where id = p_id;
  else
    raise exception 'unknown action';
  end if;
end $$;

create or replace function public.admin_review(p_reply_id bigint, p_action text, p_text text)
returns text language plpgsql security definer set search_path = '' as $$
declare st text;
begin
  select status into st from public.replies where id = p_reply_id for update;
  if st is null then return '見つからない'; end if;
  if st not in ('draft','approved') then return 'すでに処理済み'; end if;
  if p_action = 'approve' then
    update public.replies set status = 'approved', approved_at = now(), draft_text = coalesce(nullif(btrim(p_text),''), draft_text) where id = p_reply_id;
  elsif p_action = 'skip' then
    update public.replies set status = 'skipped' where id = p_reply_id;
  else
    return '不明な操作';
  end if;
  return 'ok';
end $$;

do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'admin\_%'
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
