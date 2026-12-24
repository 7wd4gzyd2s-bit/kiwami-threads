#!/bin/sh
# ローカルPostgresでDBテストを実行（PGHOST/PGPORT を指定）
set -e
for t in db_test db_functions_test; do
  D=kt_$t_$$; psql -q -U postgres -c "drop database if exists $D" -c "create database $D"
  psql -q -U postgres -d $D -v ON_ERROR_STOP=1 -f tests/supabase_stub.sql -f supabase/migrations/20261224000000_init.sql -f supabase/migrations/20261224000050_functions.sql -f supabase/migrations/20261224000060_admin.sql -f supabase/migrations/20261224000200_grants.sql -f supabase/migrations/20261224000300_stats_internal.sql -f supabase/migrations/20261224000500_review_demo.sql -f supabase/migrations/20261224000600_force_search.sql -f supabase/migrations/20261224000700_requeue.sql -f tests/$t.sql 2>&1 | grep -E "OK|ERROR" | sed 's/^.*NOTICE:  //'
done
