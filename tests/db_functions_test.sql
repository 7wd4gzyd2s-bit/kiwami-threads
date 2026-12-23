\set ON_ERROR_STOP on
grant usage on schema public to service_role; grant all on all tables in schema public to service_role; grant all on all sequences in schema public to service_role;
set role service_role;
-- 検索保存と重複
do $$ declare n int; begin
  n := save_search('麻雀', '[{"id":"A1","username":"alice","text":"三麻の仲間ほしい","timestamp":"2026-12-24T00:00:00Z"},{"id":"A2","username":"bob","text":"x","timestamp":"2026-12-24T00:00:00Z"}]'::jsonb);
  assert n=2; n := save_search('三麻', '[{"id":"A1","username":"alice","text":"dup","timestamp":"2026-12-24T00:00:00Z"}]'::jsonb); assert n=0;
  assert (select count(*) from search_runs)=2; raise notice 'OK 検索結果を保存、同じ投稿は二重に入らない'; end $$;
-- キーワードの間隔
do $$ begin assert not exists(select 1 from keywords_due() k where k in ('麻雀','三麻')); assert (select count(*) from keywords_due())=7; raise notice 'OK 検索したばかりのキーワードは間隔をあける'; end $$;
-- 取り出しは一度だけ
do $$ begin assert (select count(*) from take_new_posts(10))=2; assert (select count(*) from take_new_posts(10))=0; raise notice 'OK 同じ投稿を二重に判定しない'; end $$;
update posts set posted_at = now() - interval '1 hour';
select save_judgement((select id from posts where threads_post_id='A1'),'target',0.92,'仲間募集','m');
select save_judgement((select id from posts where threads_post_id='A2'),'target',0.60,'不確実','m');
do $$ begin assert (select count(*) from reply_candidates(10,'kiwami.jan'))=1; raise notice 'OK 確信度が低い投稿は返信候補にしない'; end $$;
do $$ begin assert (select count(*) from reply_candidates(10,'alice'))=0; raise notice 'OK 自分の投稿には返信しない'; end $$;
-- 承認モード
do $$ declare rid bigint; begin assert draft_capacity()=3; rid := save_draft((select id from posts where threads_post_id='A1'),'いいですね');
  assert (select status from replies where id=rid)='draft'; assert save_draft((select id from posts where threads_post_id='A1'),'again') is null;
  raise notice 'OK 承認モードでは下書きのまま止まる／同じ投稿に下書きは1件だけ'; end $$;
-- 送信可否
do $$ begin assert claim_send()->>'blocked'='自動返信OFF'; raise notice 'OK 自動返信OFFでは送らない'; end $$;
update settings set auto_reply_enabled=true;
do $$ begin assert claim_send()->>'blocked'='API権限が未確認'; raise notice 'OK API権限の確認前は送らない'; end $$;
select set_permission_verified(true);
update settings set active_start_hour=0, active_end_hour=24;
do $$ begin assert claim_send()->>'blocked'='送る返信がない'; raise notice 'OK 承認されていない下書きは送らない'; end $$;
update replies set status='approved', approved_at=now();
update settings set emergency_stop=true;
do $$ begin assert claim_send()->>'blocked'='緊急停止中'; raise notice 'OK 緊急停止中は送らない'; end $$;
update settings set emergency_stop=false;
do $$ declare j jsonb; begin j := claim_send(); assert j ? 'reply_id' and j->>'reply_to'='A1';
  assert claim_send()->>'blocked'='送信処理中のものがある';
  perform finish_send((j->>'reply_id')::bigint, true, 'R1', null, 200);
  assert (select status from replies where id=(j->>'reply_id')::bigint)='sent';
  assert exists(select 1 from contacted_users where username='alice');
  raise notice 'OK 1件送信→記録、送信中は次を送らない'; end $$;
-- 間隔
do $$ declare pid bigint; begin perform save_search('麻雀','[{"id":"B1","username":"carol","text":"MJで三麻","timestamp":"2026-12-24T00:00:00Z"}]'::jsonb);
  update posts set posted_at=now(), status='judged' where threads_post_id='B1'; pid:=(select id from posts where threads_post_id='B1');
  perform save_judgement(pid,'target',0.9,'x','m'); update settings set mode='auto';
  perform save_draft(pid,'わかります'); assert (select status from replies where post_id=pid)='approved';
  assert claim_send()->>'blocked'='前回の返信から間隔が足りない'; raise notice 'OK 自動モードは下書きが承認済みになる／連続投稿しない（間隔90分）'; end $$;
-- 5xx は再試行、429 で停止
update replies set sent_at = now() - interval '2 hours' where status='sent';
do $$ declare j jsonb; begin j := claim_send(); perform finish_send((j->>'reply_id')::bigint,false,null,'server error',500);
  assert (select status from replies where id=(j->>'reply_id')::bigint)='approved';
  j := claim_send(); perform finish_send((j->>'reply_id')::bigint,false,null,'rate limit',429);
  assert (select status from replies where id=(j->>'reply_id')::bigint)='failed';
  assert (select auto_reply_enabled from settings)=false; assert (select paused_reason from settings) like '%回数制限%';
  raise notice 'OK 一時的なエラーは再試行、回数制限(429)で自動返信を自動停止'; end $$;
-- 上限
update settings set auto_reply_enabled=true, max_replies_per_day=1;
do $$ begin assert claim_send()->>'blocked'='今日の上限に達した'; raise notice 'OK 1日の上限を超えて送らない'; end $$;
-- 失敗が続くと停止
update settings set max_replies_per_day=10; select log_error('send','x'); 
do $$ begin assert claim_send()->>'blocked'='失敗が続いたため自動停止'; assert (select auto_reply_enabled from settings)=false; raise notice 'OK 失敗が1日3回で自動停止'; end $$;
-- 同じ相手には30日返信しない
do $$ begin perform save_search('麻雀','[{"id":"C1","username":"alice","text":"また三麻","timestamp":"2026-12-24T00:00:00Z"}]'::jsonb);
  update posts set posted_at=now() where threads_post_id='C1'; perform save_judgement((select id from posts where threads_post_id='C1'),'target',0.95,'x','m');
  assert not exists(select 1 from reply_candidates(10,'kiwami.jan') where username='alice'); raise notice 'OK 同じ相手には30日間返信しない'; end $$;
reset role;
-- 画面側からは関数を呼べない
set role authenticated;
do $$ begin begin perform claim_send(); raise exception 'callable'; exception when insufficient_privilege then raise notice 'OK 画面側から送信関数は呼べない'; end; end $$;
reset role;
