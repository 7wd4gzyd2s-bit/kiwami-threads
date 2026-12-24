-- AI の呼び出しエラーで保留になった投稿を、次の実行で判定し直す（新しい投稿のみ）
create or replace function public.requeue_failed_judgements()
returns int language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  with s as (select * from public.settings where id = 1),
  d as (
    delete from public.judgements j using public.posts p, s
    where j.post_id = p.id and j.reason = '判定エラー'
      and p.posted_at >= now() - make_interval(hours => s.max_post_age_hours)
      and not exists (select 1 from public.replies r where r.post_id = p.id)
    returning j.post_id
  )
  update public.posts set status = 'new' where id in (select post_id from d);
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.requeue_failed_judgements() from public, anon, authenticated;
grant execute on function public.requeue_failed_judgements() to service_role;
