-- 「今すぐ1回実行」のときは検索の間隔を無視してすぐ検索する（1日の上限は守る）
drop function if exists public.keywords_due();
create or replace function public.keywords_due(p_force boolean default false)
returns setof text language sql security definer set search_path = '' as $$
  with s as (select * from public.settings where id = 1),
       used as (select count(*) c from public.search_runs where started_at >= public.jst_today_start())
  select k.keyword from public.keywords k, s, used
  where k.enabled and s.search_enabled and not s.emergency_stop
    and (p_force or k.last_searched_at is null or k.last_searched_at <= now() - make_interval(mins => s.search_interval_minutes - 5))
    and (not p_force or k.last_searched_at is null or k.last_searched_at <= now() - interval '2 minutes')
  order by k.last_searched_at nulls first
  limit greatest(0, (select max_searches_per_day from s) - (select c from used))
$$;
revoke execute on function public.keywords_due(boolean) from public, anon, authenticated;
grant execute on function public.keywords_due(boolean) to service_role;
