-- 定期実行：1時間ごとに pipeline 関数を呼ぶ（Supabase の pg_cron + pg_net）
-- 事前に Vault に 2つの秘密を登録しておく（手順書参照）：
--   project_url  : https://<プロジェクトID>.supabase.co
--   cron_secret  : ランダムな合言葉（Edge Function は Vault の値と照合する）
create extension if not exists pg_cron;
create extension if not exists pg_net;

select cron.unschedule('kiwami-pipeline') where exists (select 1 from cron.job where jobname = 'kiwami-pipeline');
select cron.schedule(
  'kiwami-pipeline',
  '7 * * * *',  -- 毎時7分
  $$
  select net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url') || '/functions/v1/pipeline',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret')
    ),
    body := '{}'::jsonb,
    timeout_milliseconds := 140000
  );
  $$
);
