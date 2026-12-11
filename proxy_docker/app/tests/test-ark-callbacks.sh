#!/bin/sh
#
# Unit test for the Ark callback and catch-up logic. Runs anywhere with sh,
# jq and flock: barkd, PostgreSQL and the notifier are replaced by stubs that
# record what they were asked to do.
#
#   cd proxy_docker/app/script && sh ../tests/test-ark-callbacks.sh

set -u

SQL_LOG=$(mktemp)
NOTIFY_LOG=$(mktemp)
ARK_LOCK_DIR=$(mktemp -d)

TRACING=
BARKD_URL=stub
BARKD_CURL_CFG=/dev/null
BARKD_TOKEN_FILE=/dev/null
GENERATION_FILE=$(mktemp)
rm -f "${GENERATION_FILE}"
BARKD_GENERATION_FILE=${GENERATION_FILE}
TOR_ADDR_WATCH_WEBHOOKS=
TOR_TXID_WATCH_WEBHOOKS=

. ./ark_manage_missed.sh
trap 'rm -f "${SQL_LOG}" "${NOTIFY_LOG}" "${GENERATION_FILE}"; rm -rf "${ARK_LOCK_DIR}"' EXIT

# --- stubs -------------------------------------------------------------------

# Watch 7 on ark1receiver with a callback. UNRESOLVED_FLOOR is the lowest
# history floor of the jobs without a movement, STALE_OFFBOARDS how many of
# those offboards are past the resolve delay.
# Labels and callback URLs contain the psql field separator on purpose.
sql() {
  printf '%s\n' "${1}" >> "${SQL_LOG}"
  case "${1}" in
    "SELECT COALESCE(MIN(history_floor), -1) FROM ark_job"*) printf '%s' "${UNRESOLVED_FLOOR:--1}" ;;
    "SELECT COUNT(*) FROM ark_job WHERE kind='offboard'"*) printf '%s' "${STALE_OFFBOARDS:-0}" ;;
    "SELECT COUNT(*) FROM ark_job WHERE kind='refresh'"*) printf '%s' "${STALE_REFRESHES:-0}" ;;
    *"SELECT COUNT(*) FROM ark_job"*"inserted_ts < CURRENT_TIMESTAMP - INTERVAL '60 seconds'"*) printf '%s' "${UNRESOLVED_OLD:-0}" ;;
    "SELECT row_to_json(t) FROM (SELECT r.id, w.callback_url"*)
      printf '{"id":11,"callback_url":"http://app/cb?a=1|2","label":"order|42","event_message":"ZXZlbnQ=","address":"ark1receiver","amount_sat":12345,"movement_id":9,"vtxos":"[\\"v-recv\\"]","expected_amount_sat":12345}' ;;
    "SELECT row_to_json(t) FROM (SELECT id, kind, label, callback_url"*)
      printf '{"id":3,"kind":"board","label":"topup-1","callback_url":"http://app/job","txid":"txid-b","movement_id":9,"vtxos":"[\\"v-board\\"]","status":"successful"}' ;;
    "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_history_floor'") printf '%s' "${FLOOR:-4}" ;;
    "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_history_seen'") printf '%s' "${SEEN:-}" ;;
    "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_history_pending'") printf '%s' "${PENDING:-}" ;;
    "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_wallet_generation'") printf '%s' "${DB_GENERATION:-}" ;;
    "SELECT COALESCE(json_agg(DISTINCT movement_id)"*) printf '%s' "${BOUND_JOBS:-[]}" ;;
    *) ;;
  esac
}

sql_params() {
  printf '%s\n' "$@" >> "${SQL_LOG}"
  case "${*}" in
    *"UPDATE ark_job SET status="*-v\ movement=5*) [ -z "${FAIL_WRITE:-}" ] || return 1 ;;
    *"SELECT payload::text FROM ark_movement"*) [ -n "${CACHED_MOVEMENT:-}" ] && printf '%s' "${CACHED_MOVEMENT}" ;;
    *"SELECT json_build_object('movementId'"*) [ -n "${CACHED_REFRESH:-}" ] && printf '%s' "${CACHED_REFRESH}" ;;
    *"SELECT GREATEST("*) [ -n "${CACHED_TOP:-}" ] && printf '%s' "${CACHED_TOP}" ;;
    *"SELECT COALESCE(json_agg(payload ORDER BY movement_id"*) [ -n "${CACHED_LIST:-}" ] && printf '%s' "${CACHED_LIST}" ;;
  esac
}

sql_stdin() {
  cat > /dev/null
  printf 'sql_stdin\n' >> "${SQL_LOG}"
  [ -n "${CACHED_VTXO_LIST:-}" ] && printf '%s' "${CACHED_VTXO_LIST}"
  return 0
}

notify_web() {
  printf '%s %s\n' "${1}" "${2}" >> "${NOTIFY_LOG}"
  echo '{"curl_code":0,"http_code":200}'
  return 0
}

# Movement 6 is still pending. EXTRA_MOVEMENTS adds to the history;
# NEW_GENERATION is written as the wallet generation while history is read.
barkd_call() {
  printf '%s %s\n' "${1}" "${2}" >> "${SQL_LOG}"
  case "${2}" in
    /history*)
      [ -z "${NEW_GENERATION:-}" ] || printf '%s' "${NEW_GENERATION}" > "${GENERATION_FILE}"
      echo '[{"id":4,"status":"successful","sent_to":[],"received_on":[],"output_vtxos":[]},
             {"id":5,"status":"successful","sent_to":[{"destination":{"type":"ark","value":"ark1payee"},"amount_sat":500}],"received_on":[],"output_vtxos":[]},
             {"id":6,"status":"pending","sent_to":[],"received_on":[],"output_vtxos":[]},
             {"id":8,"status":"successful","sent_to":[{"destination":{"type":"ark","value":"ark1payee"},"amount_sat":500}],"received_on":[],"output_vtxos":[]}'"${EXTRA_MOVEMENTS:-}"']'
      return 0 ;;
    /wallet/vtxos) echo '[{"id":"AA:0","state":{"type":"locked"}},{"id":"bb:1","state":{"type":"spendable"}}]'; return 0 ;;
    /wallet/rounds) echo '[{"id":1,"status":{"type":"pending"},"participation":{"inputs":["rr:0"]}}]'; return 0 ;;
    *) return 1 ;;
  esac
}

# --- fixtures ----------------------------------------------------------------

receive='{"id":9,"status":"successful","subsystem":{},"intended_balance_sat":12345,"effective_balance_sat":12345,"offchain_fee_sat":0,
  "sent_to":[],"received_on":[{"destination":{"type":"ark","value":"ark1receiver"},"amount_sat":12345}],
  "input_vtxos":[],"output_vtxos":["v-recv","v-board"],"exited_vtxos":[],"time":{}}'
pending='{"id":10,"status":"pending","sent_to":[],"received_on":[{"destination":{"type":"ark","value":"ark1receiver"},"amount_sat":1}],"output_vtxos":[]}'

fail=0
check() {
  if eval "${2}"; then
    echo "ok   - ${1}"
  else
    echo "FAIL - ${1}"
    fail=1
  fi
}

# --- movements ---------------------------------------------------------------

ark_process_movement "${pending}"
check "pending movements are ignored" "! grep -q 'INSERT INTO ark_receive' '${SQL_LOG}'"

ark_process_movement "${receive}"
check "received movement is recorded once per watch" \
  "[ \"\$(grep -c 'INSERT INTO ark_receive' '${SQL_LOG}')\" -eq 1 ] && grep -q '^movement=9$' '${SQL_LOG}' && grep -q '^address=ark1receiver$' '${SQL_LOG}'"
check "a receive is keyed by wallet generation and skipped only when all its VTXOs were already recorded" \
  "grep -Fq 'ON CONFLICT (wallet_generation, movement_id, ark_watching_id) DO NOTHING' '${SQL_LOG}' &&
   grep -Fq \"COALESCE(NULLIF(r.vtxos, ''), '[]')::jsonb ? v.vid\" '${SQL_LOG}' &&
   grep -Fxq 'vtxos=[\"v-recv\",\"v-board\"]' '${SQL_LOG}' && grep -Fxq 'generation=' '${SQL_LOG}'"
check "jobs bound to the movement are completed in its wallet generation" \
  "grep -Fq \"UPDATE ark_job SET status=:'job_status',\" '${SQL_LOG}' &&
   grep -Fxq 'job_status=successful' '${SQL_LOG}' && grep -Fxq 'movement=9' '${SQL_LOG}' && grep -Fxq 'generation=' '${SQL_LOG}'"
check "a receive movement is not bound to a job" "! grep -q 'UPDATE ark_job SET movement_id' '${SQL_LOG}'"

: > "${SQL_LOG}"
failed='{"id":12,"status":"failed","subsystem":{"name":"bark.board","kind":"board"},"metadata":{"chain_anchor":"txboard:0"},"sent_to":[],"received_on":[],"input_vtxos":[],"output_vtxos":["v-board"]}'
ark_process_movement "${failed}"
check "a board movement is offered with txid and outputs to the board without a movement above its floor" \
  "grep -Fq \"UPDATE ark_job SET movement_id=:'movement'::integer,\" '${SQL_LOG}' && grep -Fxq 'kind=board' '${SQL_LOG}' &&
   grep -Fxq 'movement=12' '${SQL_LOG}' && grep -Fxq 'txid=txboard' '${SQL_LOG}' && grep -Fxq 'outputs=[\"v-board\"]' '${SQL_LOG}' && grep -Fq 'history_floor < :' '${SQL_LOG}'"
check "failed movement fails its job without recording a receive" \
  "grep -Fq \"UPDATE ark_job SET status=:'job_status',\" '${SQL_LOG}' && grep -Fxq 'job_status=failed' '${SQL_LOG}' &&
   grep -Fxq 'job_error=Ark movement failed' '${SQL_LOG}' && grep -Fxq 'movement=12' '${SQL_LOG}' && ! grep -q 'INSERT INTO ark_receive' '${SQL_LOG}'"

: > "${SQL_LOG}"
canceled='{"id":14,"status":"canceled","subsystem":{"name":"bark.round","kind":"refresh"},"metadata":{"funding_txid":"txrnd"},"sent_to":[],"received_on":[],"input_vtxos":["RR:1","rr:0"],"output_vtxos":[]}'
ark_process_movement "${canceled}"
check "a refresh movement binds via superset containment and canceled status fails the job" \
  "grep -Fxq 'kind=refresh' '${SQL_LOG}' && grep -Fxq 'txid=txrnd' '${SQL_LOG}' &&
   grep -Fq \":'inputs'::jsonb @> COALESCE(NULLIF(vtxos, ''), '[]')::jsonb\" '${SQL_LOG}' &&
   grep -Fxq 'job_status=failed' '${SQL_LOG}' && grep -Fxq 'job_error=Ark movement canceled' '${SQL_LOG}'"

: > "${SQL_LOG}"
offboard='{"id":13,"status":"pending","subsystem":{"name":"bark.offboard","kind":"offboard"},"metadata":{"offboard_txid":"txoff"},"sent_to":[],"received_on":[],"input_vtxos":["BB:1","aa:0"],"output_vtxos":[]}'
ark_process_movement "${offboard}"
check "an offboard movement is offered with its VTXOs and txid while still pending" \
  "grep -Fxq 'kind=offboard' '${SQL_LOG}' && grep -Fxq 'inputs=[\"aa:0\",\"bb:1\"]' '${SQL_LOG}' &&
   grep -Fxq 'txid=txoff' '${SQL_LOG}' &&
   grep -Fq \"COALESCE(NULLIF(vtxos, ''), '[]')::jsonb = :'inputs'::jsonb\" '${SQL_LOG}' && ! grep -q 'SET status=' '${SQL_LOG}'"

# --- callbacks ---------------------------------------------------------------

: > "${SQL_LOG}"
ark_do_callbacks
check "receive callback keeps labels and URLs containing the field separator" \
  "grep -q '^http://app/cb?a=1|2 {\"id\":11,\"event\":\"ark_receive\",\"address\":\"ark1receiver\",\"label\":\"order|42\",\"eventMessage\":\"ZXZlbnQ=\",\"amount_sat\":12345,\"expectedAmount\":12345,\"movementId\":9,\"vtxos\":\\[\"v-recv\"\\]}$' '${NOTIFY_LOG}'"
check "job callback names the kind, label, txid and movement id" \
  "grep -q '^http://app/job {\"id\":3,\"event\":\"ark_board\",\"label\":\"topup-1\",\"status\":\"successful\",\"txid\":\"txid-b\",\"movementId\":9,\"vtxos\":\\[\"v-board\"\\],\"error\":null}$' '${NOTIFY_LOG}'"
check "delivered callbacks are marked and MQTT publish runs before fresh-first HTTP callbacks with bounded retries" \
  "grep -q 'UPDATE ark_receive SET calledback=true' '${SQL_LOG}' && grep -q 'UPDATE ark_job SET calledback=true' '${SQL_LOG}' &&
   grep -Fq 'COALESCE(r.callback_failures, 0) = 0 AND r.id > 0 ORDER BY r.id ASC LIMIT 25' '${SQL_LOG}' &&
   grep -Fq 'COALESCE(r.callback_failures, 0) > 0 AND COALESCE(r.callback_failures, 0) < 20 ORDER BY COALESCE(r.callback_failures, 0) ASC, r.id ASC LIMIT 5' '${SQL_LOG}' &&
   [ \"\$(grep -n 'FROM ark_ln_send' '${SQL_LOG}' | head -n1 | cut -d: -f1)\" -lt \"\$(grep -n 'FROM ark_receive r JOIN' '${SQL_LOG}' | head -n1 | cut -d: -f1)\" ]"

: > "${SQL_LOG}"
: > "${NOTIFY_LOG}"
ark_do_callbacks fresh
check "fresh callback mode drains callback_failures = 0 without querying failed retries" \
  "grep -Fq 'COALESCE(r.callback_failures, 0) = 0' '${SQL_LOG}' && ! grep -Fq 'COALESCE(r.callback_failures, 0) > 0' '${SQL_LOG}' && [ -s '${NOTIFY_LOG}' ]"

# --- catch-up ----------------------------------------------------------------

: > "${SQL_LOG}"
ark_manage_missed
check "catch-up stops below the oldest pending movement" \
  "grep -q '^floor=5$' '${SQL_LOG}'"
check "catch-up processes final movements above the floor" \
  "grep -Fxq 'movement=8' '${SQL_LOG}'"
check "catch-up remembers the highest movement seen and the pending ones" \
  "grep -q '^seen=8$' '${SQL_LOG}' && grep -Fxq 'pending=[6]' '${SQL_LOG}' && [ \"\$(grep -c 'INSERT INTO cyphernode_props' '${SQL_LOG}')\" -eq 1 ]"
check "catch-up records the wallet generation it read history from" \
  "grep -Fq \"property='ark_wallet_generation' AND value IS DISTINCT FROM :'generation'\" '${SQL_LOG}' && grep -Fxq 'generation=' '${SQL_LOG}'"
check "catch-up without unresolved jobs neither binds nor fails any" \
  "! grep -q 'UPDATE ark_job SET movement_id' '${SQL_LOG}' && ! grep -q \"SET status='failed'\" '${SQL_LOG}'"

: > "${SQL_LOG}"
UNRESOLVED_FLOOR=6 STALE_OFFBOARDS=1 STALE_REFRESHES=1 EXTRA_MOVEMENTS=',{"id":3,"status":"successful","subsystem":{"name":"bark.board"}},{"id":9,"status":"pending","subsystem":{"name":"bark.board"}},{"id":7,"status":"pending","subsystem":{"name":"bark.offboard"},"input_vtxos":["x:0"]},{"id":11,"status":"pending","subsystem":{"name":"bark.round","kind":"refresh"},"input_vtxos":["r:0"]}' ark_manage_missed
check "catch-up offers pending board, offboard and refresh movements above the lowest unresolved floor, oldest first" \
  "[ \"\$(grep -c \"UPDATE ark_job SET movement_id=:'movement'::integer,\" '${SQL_LOG}')\" -eq 3 ] &&
   [ \"\$(grep -E '^movement=(7|9|11)$' '${SQL_LOG}' | tr '\\n' ' ')\" = 'movement=7 movement=9 movement=11 ' ]"
check "a board still without a movement after the resolve delay is failed" \
  "grep -Fq \"UPDATE ark_job SET status='failed', error='No board movement appeared in the wallet history; nothing was boarded' WHERE kind='board' AND status='pending' AND movement_id IS NULL AND history_floor IS NOT NULL AND wallet_generation='' AND inserted_ts < CURRENT_TIMESTAMP - INTERVAL '3600 seconds'\" '${SQL_LOG}'"
check "an offboard without a movement is failed only if none of its VTXOs is locked" \
  "grep -Fq \"NOT COALESCE(NULLIF(vtxos, ''), '[]')::jsonb ?| ARRAY(SELECT jsonb_array_elements_text(:\" '${SQL_LOG}' && grep -Fxq 'locked=[\"aa:0\"]' '${SQL_LOG}'"
check "a stale refresh is failed only if none of its VTXOs is locked or in a pending round" \
  "grep -Fq 'kind='\''refresh'\'' AND status='\''pending'\''' '${SQL_LOG}' && grep -Fxq 'held=[\"aa:0\",\"rr:0\"]' '${SQL_LOG}'"

: > "${SQL_LOG}"
EXTRA_MOVEMENTS=',{"id":10,"status":"canceled","subsystem":{"name":"bark.offboard"},"input_vtxos":["c:0"]}' ark_manage_missed
check "catch-up processes canceled movements above the floor" \
  "grep -Fxq 'movement=10' '${SQL_LOG}' && grep -Fxq 'job_error=Ark movement canceled' '${SQL_LOG}'"

: > "${SQL_LOG}"
NEW_GENERATION=0a1b ark_manage_missed
check "catch-up stops when the wallet generation changes while it reads history" \
  "! grep -q 'ark_wallet_generation' '${SQL_LOG}' && ! grep -q 'INSERT INTO cyphernode_props' '${SQL_LOG}'"
: > "${SQL_LOG}"
ark_manage_missed
check "the next catch-up runs in the new generation" \
  "grep -Fxq 'generation=0a1b' '${SQL_LOG}' && grep -Fq \"wallet_generation='0a1b'\" '${SQL_LOG}'"
printf 'not-hex' > "${GENERATION_FILE}"
: > "${SQL_LOG}"
check "an unreadable wallet generation stops the catch-up before history" \
  "! ark_manage_missed && ! grep -q 'GET /history' '${SQL_LOG}'"
rm -f "${GENERATION_FILE}"

# A second catch-up with nothing new must not replay movement 8 (final, already
# seen) while movement 6 is still pending.
: > "${SQL_LOG}"
FLOOR=5 SEEN=8 PENDING='[6]' ark_manage_missed
check "catch-up does not replay movements it already processed" \
  "! grep -Fxq 'movement=8' '${SQL_LOG}'"

: > "${SQL_LOG}"
FLOOR=5 SEEN=8 PENDING='[6]' BOUND_JOBS='[4]' ark_manage_missed
check "a pending job bound below the cursor is reconciled" "grep -Fxq 'movement=4' '${SQL_LOG}'"

: > "${SQL_LOG}"
check "catch-up leaves the cursor unchanged after a failed movement write" \
  "! FAIL_WRITE=1 ark_manage_missed && ! grep -q 'INSERT INTO cyphernode_props' '${SQL_LOG}'"

# While another catch-up holds the lock, a new one returns without reading history.
: > "${SQL_LOG}"
( flock 7; sleep 2 ) 7>"${ARK_LOCK_DIR}/ark-manage-missed.lock" &
sleep 0.5
check "a busy catch-up lock leaves the request retryable" "! ark_manage_missed"
wait
check "a catch-up already in progress makes a new one skip" \
  "! grep -q 'GET /history' '${SQL_LOG}'"

check "runtime lock open failures propagate from both workers" \
  "! ARK_LOCK_DIR='${ARK_LOCK_DIR}/missing' ark_manage_missed 2>/dev/null && ! ARK_LOCK_DIR='${ARK_LOCK_DIR}/missing' ark_do_callbacks 2>/dev/null"

# Verify Postgres ark_movement cache avoids barkd /history on hot paths.
: > "${SQL_LOG}"
out_cached=$(CACHED_MOVEMENT='{"id":5,"status":"successful"}' ark_getmovement 5)
check "ark_getmovement serves cached Postgres movement without calling barkd /history" \
  "printf '%s' '${out_cached}' | jq -e '.id == 5' > /dev/null && ! grep -q 'GET /history' '${SQL_LOG}'"

: > "${SQL_LOG}"
out_miss=$(ark_getmovement 5)
check "ark_getmovement falls back to barkd /history on cache miss and caches it" \
  "printf '%s' '${out_miss}' | jq -e '.id == 5' > /dev/null && grep -Fxq 'GET /history' '${SQL_LOG}' && grep -Fq 'INSERT INTO ark_movement' '${SQL_LOG}'"

: > "${SQL_LOG}"
top_cached=$(CACHED_TOP=42 ark_history_top)
check "ark_history_top serves cached max movement_id without calling barkd /history" \
  "[ '${top_cached}' = '42' ] && ! grep -q 'GET /history' '${SQL_LOG}'"

# Periodic mode skips full /history scan when stream is healthy and synced recently,
# while still running ark_do_callbacks; falls back to /history when stream is stale.
: > "${SQL_LOG}"
: > "${NOTIFY_LOG}"
date +%s > "${ARK_LOCK_DIR}/ark-stream-healthy"
date +%s > "${ARK_LOCK_DIR}/ark-history-synced"
ark_manage_missed periodic
check "periodic catch-up skips barkd /history while stream is healthy and delivers callbacks" \
  "! grep -q 'GET /history' '${SQL_LOG}' && [ -s '${NOTIFY_LOG}' ]"

: > "${SQL_LOG}"
echo 0 > "${ARK_LOCK_DIR}/ark-stream-healthy"
ark_manage_missed periodic
check "periodic catch-up scans barkd /history when stream heartbeat is stale" \
  "grep -Fxq 'GET /history' '${SQL_LOG}' && grep -Fxq 'sql_stdin' '${SQL_LOG}'"

# Filtered POST /ark_listmovements serves narrow queries from Postgres cache when fresh,
# falls back to barkd /history when stale, and always hits barkd for address queries.
date +%s > "${ARK_LOCK_DIR}/ark-stream-healthy"
date +%s > "${ARK_LOCK_DIR}/ark-history-synced"

: > "${SQL_LOG}"
out_lim=$(CACHED_LIST='[{"id":8,"status":"successful"}]' ark_listmovements '{"limit":1}')
check "ark_listmovements limit=1 serves cached Postgres top movement without barkd /history" \
  "printf '%s' '${out_lim}' | jq -e 'length == 1 and .[0].id == 8' > /dev/null && ! grep -q 'GET /history' '${SQL_LOG}'"

: > "${SQL_LOG}"
out_pend=$(CACHED_LIST='[{"id":6,"status":"pending"}]' ark_listmovements '{"status":"pending"}')
check "ark_listmovements status=pending serves cached Postgres rows without barkd /history" \
  "printf '%s' '${out_pend}' | jq -e 'length == 1 and .[0].status == \"pending\"' > /dev/null && ! grep -q 'GET /history' '${SQL_LOG}'"

: > "${SQL_LOG}"
out_vtxo=$(CACHED_VTXO_LIST='[{"id":6,"status":"pending","input_vtxos":["v1:0"]}]' ark_listmovements '{"input_vtxos":["v1:0"],"include_pending":true}')
check "ark_listmovements input_vtxos streams through sql_stdin without barkd /history" \
  "printf '%s' '${out_vtxo}' | jq -e 'length == 1 and .[0].id == 6' > /dev/null && grep -Fxq 'sql_stdin' '${SQL_LOG}' && ! grep -q 'GET /history' '${SQL_LOG}'"

: > "${SQL_LOG}"
out_addr=$(ark_listmovements '{"address":"ark1qpzry9x8gf2tvdw0s3jn54khce6mua7lqpzry9x8gf2tvdw0s3jn54khce6mua7l","after_id":5}')
check "ark_listmovements address+after_id hits authoritative barkd filtered history" \
  "printf '%s' '${out_addr}' | jq -e '[.[].id] == [6,8]' > /dev/null && grep -Fxq 'GET /history?type=ark&value=ark1qpzry9x8gf2tvdw0s3jn54khce6mua7lqpzry9x8gf2tvdw0s3jn54khce6mua7l' '${SQL_LOG}'"

: > "${SQL_LOG}"
echo 0 > "${ARK_LOCK_DIR}/ark-stream-healthy"
out_stale=$(ark_listmovements '{"limit":1}')
check "ark_listmovements falls back to barkd /history when stream heartbeat is stale" \
  "printf '%s' '${out_stale}' | jq -e 'length == 1 and .[0].id == 8' > /dev/null && grep -Fxq 'GET /history' '${SQL_LOG}'"

: > "${SQL_LOG}"
: > "${NOTIFY_LOG}"
rm -f "${ARK_LOCK_DIR}/ark-callbacks-dirty"
ark_manage_missed async
check "async catch-up touches callbacks-dirty instead of blocking synchronously on HTTP callbacks" \
  "[ -e '${ARK_LOCK_DIR}/ark-callbacks-dirty' ] && [ ! -s '${NOTIFY_LOG}' ] && grep -Fxq 'sql_stdin' '${SQL_LOG}'"

exit ${fail}
