-- 集計は管理APIの中からだけ使う（キーの種類に関係なく動くよう、関数内の役割チェックをやめて実行権限で絞る）
create or replace function public.today_stats()
returns json language sql stable security definer set search_path = '' as $$
  with d as (select (date_trunc('day', now() at time zone 'Asia/Tokyo') at time zone 'Asia/Tokyo') as start)
  select json_build_object(
    'searches', (select count(*) from public.search_runs, d where started_at >= d.start),
    'posts_found', (select count(*) from public.posts, d where found_at >= d.start),
    'judged_target', (select count(*) from public.judgements, d where created_at >= d.start and verdict = 'target'),
    'judged_total', (select count(*) from public.judgements, d where created_at >= d.start),
    'sent', (select count(*) from public.replies, d where status = 'sent' and sent_at >= d.start),
    'failed', (select count(*) from public.replies, d where status = 'failed' and created_at >= d.start),
    'awaiting_approval', (select count(*) from public.replies where status = 'draft'),
    'approved_queue', (select count(*) from public.replies where status = 'approved')
  )
$$;
revoke execute on function public.today_stats() from public, anon, authenticated;
grant execute on function public.today_stats() to service_role;
