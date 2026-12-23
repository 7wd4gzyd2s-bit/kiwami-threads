-- 「新しいテーブルにAPIアクセスを自動付与」をオフにしたプロジェクトでも動くよう、必要な権限を明示する
grant usage on schema public to anon, authenticated, service_role;
grant select, insert, update, delete on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;
grant select on all tables in schema public to authenticated;  -- 中身は RLS で管理者だけに絞られる
