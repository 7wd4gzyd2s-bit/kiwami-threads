# 麻雀の極 Threads自動集客システム

Threads 公式API で麻雀の投稿を検索し、Claude が「返信してよい投稿か」を判定して、自然な返信を少しずつ送る仕組みです。iPhone の管理画面から操作します。

- 公式API（graph.threads.net）だけを使います。スクレイピングや非公式なブラウザ操作はしません。
- `threads_keyword_search` の権限が確認できるまで、返信は一切送られません（データベース側で止めています）。
- 最初は「承認モード・自動返信OFF・1日3件・90分あける・9〜22時」で始まります。

## 構成

| 場所 | 中身 |
|---|---|
| `supabase/migrations/` | テーブル、重複防止、RLS、送信可否の判定、管理操作、1時間ごとの実行 |
| `supabase/functions/pipeline` | 定期実行（検索 → 判定 → 下書き → 最大1件送信） |
| `supabase/functions/admin` | 管理画面のAPI（ログインした管理者だけ） |
| `supabase/functions/oauth` | Threads 連携、Meta からのアンインストール・削除通知 |
| `supabase/functions/_shared` | 処理の本体（判定ルール、返信チェック、API呼び出し） |
| `docs/index.html` | iPhone 用の管理画面（GitHub Pages で公開） |
| `docs/privacy.html` | プライバシーポリシー（Meta の審査で使う） |
| `tests/` | テスト（ローカル Postgres と偽の API を使う） |

## テスト

```
PGHOST=... PGPORT=... ./tests/run_db_tests.sh
PGHOST=... PGPORT=... node --test tests/*.test.ts
```

GitHub に push すると自動でテストが走り、通ったら Supabase に反映されます（`.github/workflows`）。

## 秘密の値

`.env.example` の値は Supabase の Edge Functions → Secrets に登録します。リポジトリには書きません。
