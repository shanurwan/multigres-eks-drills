#!/usr/bin/env bash
# Between runs: drops the migration and its connection through the run's open gateway session,
# drops the migrated tables on the target, and lifts the cutover's fence on the source
# application role (quiesce_roles), so the next run starts from the same place. Rows the target
# wrote after a cutover come back to the source with the target's ids, and nothing moves the
# source's sequences past them, so they are moved here too (otherwise the next run's source
# inserts fail on orders_pkey until nextval walks past those ids; seen in b4/b5).
#   production-scenario/migration/scripts/reset.sh RUN
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
run="${1:?run}"; ns=migration-src; m="m_${run//-/_}"; c="src_${run//-/_}"
pod() { kubectl -n "$ns" exec app -- sh -c "$1"; }
sql() { kubectl -n "$ns" exec app -- sh -c 'printf "%s\n" "$1" >> /tmp/ctl.sql' _ "$1"; }
n=$(pod "wc -l < /out/$run/ctl.log")
sql "DROP MIGRATION IF EXISTS $m FORCE;"
sql "DROP CONNECTION IF EXISTS $c;"
sql "DROP TABLE IF EXISTS orders, transfers, accounts, bystander;"
sql '\quit'
for i in $(seq 1 60); do pod "tail -n +$((n + 1)) /out/$run/ctl.log" | grep -q quit && break; sleep 1; done
pod "tail -n +$((n + 1)) /out/$run/ctl.log"
kubectl -n "$ns" exec pg-source-0 -- psql -U postgres -d app -v ON_ERROR_STOP=1 -c "ALTER ROLE app CONNECTION LIMIT -1" -c "ALTER ROLE app RESET ALL" \
  -c "GRANT CONNECT ON DATABASE app TO app" \
  -c "SELECT setval('orders_id_seq', (SELECT max(id) FROM orders)), setval('transfers_id_seq', (SELECT max(id) FROM transfers))" \
  -c "select subname from pg_subscription" -c "select slot_name from pg_replication_slots" -c "select pubname from pg_publication"
