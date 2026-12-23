\set ON_ERROR_STOP on
grant usage on schema public to anon, authenticated, service_role;
grant select on all tables in schema public to anon, authenticated;
grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;
-- 1 初期設定が安全側か
do $$ declare s record; begin select * into s from settings; 
 assert s.auto_reply_enabled = false and s.mode='approval' and s.max_replies_per_day=3 and s.min_interval_minutes=90 and s.min_confidence=0.85 and s.permission_verified=false, 'defaults'; 
 assert (select count(*) from keywords)=9, 'keywords'; raise notice 'OK 初期設定は安全側（自動OFF・承認モード・1日3件・90分・0.85）／キーワード9個'; end $$;
-- 2 投稿IDの重複防止
insert into posts(threads_post_id,username,text) values ('P1','u1','麻雀やりたい');
do $$ begin begin insert into posts(threads_post_id) values ('P1'); raise exception 'dup allowed'; exception when unique_violation then raise notice 'OK 同じ投稿IDは二重に保存できない'; end; end $$;
-- 3 同じ投稿への二重返信防止
insert into replies(post_id,draft_text) values ((select id from posts where threads_post_id='P1'),'こんにちは');
do $$ begin begin insert into replies(post_id,draft_text) values ((select id from posts where threads_post_id='P1'),'別の文'); raise exception 'dup reply'; exception when unique_violation then raise notice 'OK 同じ投稿に二回返信できない'; end; end $$;
-- 4 500文字超は保存できない
do $$ begin begin insert into posts(threads_post_id) values ('P2'); insert into replies(post_id,draft_text) values ((select id from posts where threads_post_id='P2'),repeat('あ',501)); raise exception 'long ok'; exception when check_violation then raise notice 'OK 500文字を超える返信は保存できない'; end; end $$;
-- 5 設定の範囲外は拒否
do $$ begin begin update settings set max_replies_per_day=500; raise exception 'range'; exception when check_violation then raise notice 'OK 返信件数の上限を極端な値にできない'; end; end $$;
-- 6 RLS：未ログイン・管理者以外は何も見えない、管理者は読める、書き込めない
insert into admins values ('owner@example.com');
set role anon; do $$ begin assert (select count(*) from posts)=0, 'anon sees'; raise notice 'OK 未ログインでは何も見えない'; end $$; reset role;
set role authenticated; select set_config('request.jwt.claims','{"email":"stranger@example.com"}',false);
do $$ begin assert (select count(*) from posts)=0 and (select count(*) from settings)=0, 'stranger sees'; raise notice 'OK 管理者以外のアカウントでは何も見えない'; end $$;
select set_config('request.jwt.claims','{"email":"owner@example.com"}',false);
do $$ begin assert (select count(*) from posts)>=1, 'admin cannot see'; raise notice 'OK 管理者は読める'; end $$;
do $$ begin begin update settings set auto_reply_enabled=true; if (select auto_reply_enabled from settings) then raise exception 'admin direct write'; end if; raise notice 'OK 画面から直接DBを書き換えられない（必ず管理APIを通る）'; exception when insufficient_privilege then raise notice 'OK 画面から直接DBを書き換えられない（必ず管理APIを通る）'; end; end $$;
-- 7 トークンは見えない
do $$ begin begin perform * from get_threads_token(); raise exception 'token visible'; exception when insufficient_privilege then raise notice 'OK アクセストークンは管理者画面からも読めない'; end; end $$;
reset role;
-- 8 service_role はトークン保存・読込・集計できる
grant execute on function get_threads_token(), set_threads_token(text,timestamptz), today_stats() to service_role;
set role service_role;
select set_threads_token('tok', now()+interval '60 days');
do $$ begin assert (select access_token from get_threads_token())='tok'; assert (today_stats()->>'posts_found')::int>=1; raise notice 'OK サーバー側はトークン保存と今日の集計ができる'; end $$;
reset role;
