-- 麻雀の極 Threads自動集客システム：初期スキーマ
-- すべてのテーブルで RLS を有効にし、許可した管理者（admins テーブルのメール）だけが読めるようにする。
-- 書き込みは Edge Functions（service_role）経由でのみ行う。

create extension if not exists pgcrypto;

-- 管理者（管理画面にログインできるメールアドレス）
create table if not exists public.admins (
  email text primary key,
  created_at timestamptz not null default now()
);

-- 動作設定（1行だけ）
create table if not exists public.settings (
  id int primary key default 1 check (id = 1),
  auto_reply_enabled boolean not null default false,          -- 自動返信スイッチ（初期OFF）
  mode text not null default 'approval' check (mode in ('approval','auto')),
  emergency_stop boolean not null default false,               -- 緊急停止
  search_enabled boolean not null default true,
  permission_verified boolean not null default false,          -- threads_keyword_search の審査済みをAPIで確認できたか
  max_replies_per_day int not null default 3 check (max_replies_per_day between 0 and 50),
  min_interval_minutes int not null default 90 check (min_interval_minutes between 10 and 1440),
  active_start_hour int not null default 9 check (active_start_hour between 0 and 23),
  active_end_hour int not null default 22 check (active_end_hour between 1 and 24),
  min_confidence numeric(3,2) not null default 0.85 check (min_confidence between 0.5 and 1),
  max_post_age_hours int not null default 24 check (max_post_age_hours between 1 and 168),
  user_cooldown_days int not null default 30 check (user_cooldown_days between 1 and 365),
  max_judgements_per_run int not null default 15 check (max_judgements_per_run between 0 and 100),
  max_searches_per_day int not null default 120 check (max_searches_per_day between 0 and 2000),
  search_interval_minutes int not null default 60 check (search_interval_minutes between 15 and 1440),
  max_failures_per_day int not null default 3 check (max_failures_per_day between 1 and 50),
  paused_reason text,
  club_profile text not null default '麻雀の極（大人の麻雀倶楽部）：招待制のオンライン麻雀ラウンジ。三人麻雀が中心、対局はMJアプリ、24時間卓が立つ、見学無料、落ち着いて打ちたい大人向け。案内はプロフィールの公式LINEから。',
  updated_at timestamptz not null default now()
);
insert into public.settings (id) values (1) on conflict (id) do nothing;

-- 検索キーワード
create table if not exists public.keywords (
  id bigserial primary key,
  keyword text not null unique check (length(keyword) between 1 and 50),
  enabled boolean not null default true,
  last_searched_at timestamptz,
  created_at timestamptz not null default now()
);
insert into public.keywords (keyword) values
  ('麻雀'),('三麻'),('MJ'),('MJ麻雀'),('ネット麻雀'),('麻雀仲間'),('三人麻雀'),('麻雀募集'),('オンライン麻雀')
on conflict (keyword) do nothing;

-- 検索1回ごとの記録
create table if not exists public.search_runs (
  id bigserial primary key,
  keyword text not null,
  started_at timestamptz not null default now(),
  result_count int not null default 0,
  new_count int not null default 0,
  error text
);
create index if not exists search_runs_started_idx on public.search_runs (started_at desc);

-- 見つけた投稿（投稿IDで一意）
create table if not exists public.posts (
  id bigserial primary key,
  threads_post_id text not null unique,
  username text,
  text text,
  permalink text,
  posted_at timestamptz,
  keyword text,
  status text not null default 'new' check (status in ('new','prefiltered_out','queued','judged')),
  prefilter_reason text,
  found_at timestamptz not null default now()
);
create index if not exists posts_status_idx on public.posts (status, found_at);
create index if not exists posts_found_idx on public.posts (found_at desc);

-- AI判定
create table if not exists public.judgements (
  id bigserial primary key,
  post_id bigint not null unique references public.posts(id) on delete cascade,
  verdict text not null check (verdict in ('target','hold','reject')),
  confidence numeric(3,2) not null check (confidence between 0 and 1),
  reason text,
  model text,
  created_at timestamptz not null default now()
);
create index if not exists judgements_created_idx on public.judgements (created_at desc);

-- 返信（1投稿につき1件だけ：post_id に一意制約）
create table if not exists public.replies (
  id bigserial primary key,
  post_id bigint not null unique references public.posts(id) on delete cascade,
  draft_text text not null check (char_length(draft_text) between 1 and 500),
  status text not null default 'draft' check (status in ('draft','approved','sending','sent','failed','skipped')),
  threads_reply_id text unique,
  attempts int not null default 0,
  error text,
  created_at timestamptz not null default now(),
  approved_at timestamptz,
  sent_at timestamptz
);
create index if not exists replies_status_idx on public.replies (status, created_at);
create index if not exists replies_sent_idx on public.replies (sent_at desc);

-- 返信した相手（30日ルール用）
create table if not exists public.contacted_users (
  username text primary key,
  last_replied_at timestamptz not null default now()
);

-- エラー履歴
create table if not exists public.error_logs (
  id bigserial primary key,
  source text not null,
  message text not null,
  detail text,
  created_at timestamptz not null default now()
);
create index if not exists error_logs_created_idx on public.error_logs (created_at desc);

-- Threads のアクセストークン（API から見えない private スキーマに置く）
create schema if not exists private;
create table if not exists private.threads_token (
  id int primary key default 1 check (id = 1),
  access_token text not null,
  expires_at timestamptz,
  updated_at timestamptz not null default now()
);
revoke all on schema private from public;

create or replace function public.get_threads_token()
returns table (access_token text, expires_at timestamptz)
language sql security definer set search_path = '' as $$
  select t.access_token, t.expires_at from private.threads_token t where t.id = 1
$$;
create or replace function public.set_threads_token(p_token text, p_expires_at timestamptz)
returns void language sql security definer set search_path = '' as $$
  insert into private.threads_token (id, access_token, expires_at, updated_at)
  values (1, p_token, p_expires_at, now())
  on conflict (id) do update set access_token = excluded.access_token, expires_at = excluded.expires_at, updated_at = now()
$$;
revoke execute on function public.get_threads_token() from public;
revoke execute on function public.set_threads_token(text, timestamptz) from public;

-- 管理者かどうか（ログイン中のメールが admins にあるか）
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.admins a where a.email = lower(coalesce(auth.jwt() ->> 'email', '')))
$$;

-- RLS：全テーブル有効。管理者は読むだけ。書き込みポリシーは作らない（service_role のみ書ける）
do $$
declare t text;
begin
  foreach t in array array['admins','settings','keywords','search_runs','posts','judgements','replies','contacted_users','error_logs'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists admin_read on public.%I', t);
    execute format('create policy admin_read on public.%I for select to authenticated using (public.is_admin())', t);
  end loop;
end $$;

-- 管理画面の集計（日本時間の「今日」）
create or replace function public.today_stats()
returns json language sql stable security definer set search_path = '' as $$
  with d as (select (date_trunc('day', now() at time zone 'Asia/Tokyo') at time zone 'Asia/Tokyo') as start)
  select case when not (public.is_admin() or coalesce(auth.jwt() ->> 'role','') = 'service_role') then null else json_build_object(
    'searches', (select count(*) from public.search_runs, d where started_at >= d.start),
    'posts_found', (select count(*) from public.posts, d where found_at >= d.start),
    'judged_target', (select count(*) from public.judgements, d where created_at >= d.start and verdict = 'target'),
    'judged_total', (select count(*) from public.judgements, d where created_at >= d.start),
    'sent', (select count(*) from public.replies, d where status = 'sent' and sent_at >= d.start),
    'failed', (select count(*) from public.replies, d where status = 'failed' and created_at >= d.start),
    'awaiting_approval', (select count(*) from public.replies where status = 'draft'),
    'approved_queue', (select count(*) from public.replies where status = 'approved')
  ) end
$$;
revoke execute on function public.today_stats() from public;

-- 画面（anon / authenticated）からの書き込み権限は与えない。念のため明示的に取り消す
revoke insert, update, delete, truncate on all tables in schema public from anon, authenticated;
grant execute on function public.get_threads_token(), public.set_threads_token(text, timestamptz), public.today_stats() to service_role;
grant execute on function public.today_stats() to authenticated;  -- 中身は is_admin で絞る
