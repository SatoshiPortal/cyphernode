#!/bin/sh
#
# Unit test for Ark send, board, offboard and watch request handling with
# stubbed barkd, PostgreSQL and broker. Runs anywhere with sh and jq.
#
#   cd proxy_docker/app/script && sh ../tests/test-ark-send.sh

set -u

SQL_LOG=$(mktemp)
BARKD_LOG=$(mktemp)
MQTT_LOG=$(mktemp)
trap 'rm -f "${SQL_LOG}" "${BARKD_LOG}" "${MQTT_LOG}"' EXIT

TRACING=
BARKD_URL=stub
BARKD_CURL_CFG=/dev/null
BARKD_TOKEN_FILE=/dev/null

. ./ark_watchrequest.sh

fail=0
jqcheck() {
  [ "$(printf '%s' "${1}" | jq -r "${2}" 2>/dev/null)" = "true" ]
}
check() {
  if eval "${2}"; then
    echo "ok   - ${1}"
  else
    echo "FAIL - ${1}"
    fail=1
  fi
}

# --- stubs -------------------------------------------------------------------

DEST=ark1qpzry9x8gf2tvdw0s3jn54khce6mua7lqpzry9x8gf2tvdw0s3jn54khce6mua7l

# Movements 4 and 5 already paid 500 sats to DEST. Movement 6 appears once
# /wallet/send has been called; NEW_MOVEMENTS adds more look-alikes.
BARKD_MODE=ok
CONNECTED=true
NEW_MOVEMENTS=
SQL_MODE=ok
barkd_call() {
  rm -f "$(barkd_http_code_file)"
  printf '%s %s\n' "${1}" "${2}" >> "${BARKD_LOG}"
  [ -z "${3:-}" ] || printf 'body %s\n' "${3}" >> "${BARKD_LOG}"
  [ "${1}" != POST ] || printf 'barkd POST %s\n' "${2}" >> "${SQL_LOG}"
  if [ "${LOCK_READ_ONCE:-}" = true ] && [ "${2}" = /wallet/connected ] && [ ! -e "${BARKD_LOG}.read-lock" ]; then
    touch "${BARKD_LOG}.read-lock"
    printf 409 > "$(barkd_http_code_file)"
    echo '{"message":"database is locked"}'
    return 2
  fi
  if [ -n "${LOCK_SEND_ONCE:-}" ] && [ "${2}" = /wallet/send ] && [ ! -e "${BARKD_LOG}.send-lock" ]; then
    touch "${BARKD_LOG}.send-lock"
    printf 409 > "$(barkd_http_code_file)"
    echo '{"message":"database is locked"}'
    return 2
  fi
  case "${BARKD_MODE}" in
    ok)
      case "${2}" in
        /wallet/send) echo '{"message":"Payment sent successfully"}'; return 0 ;;
        /wallet/connected) echo "{\"connected\":${CONNECTED}}"; return 0 ;;
        /history*)
          movements='{"id":4,"status":"successful","sent_to":[{"destination":{"type":"ark","value":"'${DEST}'"},"amount_sat":500}]},{"id":5,"status":"successful","sent_to":[{"destination":{"type":"ark","value":"'${DEST}'"},"amount_sat":500}]}'
          if grep -q '^POST /wallet/send$' "${BARKD_LOG}" &&
             { [ "${LOCK_SEND_ONCE:-}" != uncommitted ] || [ "$(grep -c '^POST /wallet/send$' "${BARKD_LOG}")" -ge 2 ]; }; then
            movements="${movements}"',{"id":6,"status":"successful","sent_to":[{"destination":{"type":"ark","value":"'${DEST}'"},"amount_sat":500}]}'"${NEW_MOVEMENTS}"
          fi
          echo "[${movements}]"; return 0 ;;
        /boards/board-amount) echo '{"funding_tx":{"txid":"txid-b"},"vtxos":["v1"],"movement_id":14,"amount_sat":998}'; return 0 ;;
        /boards/funding-address) echo '{"address":"bcrt1pboardaddr","expiry_height":6800,"funding":{"address":"bcrt1pboardaddr","expiry_height":6800}}'; return 0 ;;
        /boards/board-psbt) echo '{"funding_tx":{"txid":"txid-psbt"},"vtxos":["v-psbt"],"movement_id":19,"amount_sat":49700}'; return 0 ;;
        /wallet/offboard/vtxos) echo '{"offboard_txid":"txid-o","movement_id":15}'; return 0 ;;
        /wallet/vtxos) echo "${VTXOS:-[]}"; return 0 ;;
      esac ;;
    down) rm -f "$(barkd_http_code_file)"; return 1 ;;
    down_after)
      case "${2}" in
        /history*) echo '[]'; return 0 ;;
        /wallet/connected) echo '{"connected":true}'; return 0 ;;
        *) rm -f "$(barkd_http_code_file)"; return 1 ;;
      esac ;;
    server_error_after)
      case "${2}" in
        /history*) echo '[]'; return 0 ;;
        *) printf 503 > "$(barkd_http_code_file)"; echo '{"message":"service unavailable"}'; return 2 ;;
      esac ;;
    no_history)
      case "${2}" in
        /history*) rm -f "$(barkd_http_code_file)"; return 1 ;;
        /wallet/send) echo '{"message":"Payment sent successfully"}'; return 0 ;;
        /wallet/connected) echo '{"connected":true}'; return 0 ;;
        *) rm -f "$(barkd_http_code_file)"; return 1 ;;
      esac ;;
    refused)
      case "${2}" in
        /wallet/connected) echo '{"connected":true}'; return 0 ;;
        /history*) echo '[]'; return 0 ;;
        /wallet/send) printf 409 > "$(barkd_http_code_file)"; echo '{"message":"Insufficient money available. Needed 0.00001000 BTC but 0.00000500 BTC is available"}'; return 2 ;;
        *) printf 422 > "$(barkd_http_code_file)"; echo '{"message":"insufficient funds"}'; return 2 ;;
      esac ;;
    server_error) printf 503 > "$(barkd_http_code_file)"; echo '{"message":"service unavailable"}'; return 2 ;;
  esac
}

sql() {
  printf '%s\n' "${1}" >> "${SQL_LOG}"
  case "${1}" in
    "SELECT id FROM ark_job WHERE label='dupjob'") printf '29' ;;
    "SELECT id FROM ark_job WHERE label="*) ;;
    "SELECT label FROM ark_job WHERE kind='board' AND status='pending' AND movement_id IS NULL"*) printf 'topup-lost' ;;
    "INSERT INTO ark_job (kind, label, callback_url, vtxos, history_floor, wallet_generation, status) VALUES ('board', 'topup-busy'"*) ;;
    "INSERT INTO ark_job"*)
      [ "${SQL_MODE}" != fail_insert ] || return 1
      printf '9' ;;
    "UPDATE ark_job"*) [ "${SQL_MODE}" != fail_update ] ;;
    "SELECT row_to_json(t) FROM (SELECT id, kind, label, status, txid, movement_id, vtxos, callback_url, calledback, error FROM ark_job WHERE label='dupjob') t")
      printf '%s\n' '{"id":29,"kind":"board","label":"dupjob","status":"successful","txid":"txid-existing","movement_id":23,"vtxos":"[\"existing-vtxo\"]","callback_url":null,"calledback":true,"error":null}' ;;
    *) ;;
  esac
}

psql() {
  local statement
  statement=$(cat)
  printf '%s\n' "${statement}" "$@" >> "${SQL_LOG}"
  [ "${SQL_MODE}" != fail_watch ] || return 1
  case "${statement}" in
    "INSERT INTO ark_watching"*) printf '7' ;;
  esac
}

mosquitto_pub() {
  printf '%s %s\n' "${4}" "${6}" >> "${MQTT_LOG}"
}

# --- ark_send ----------------------------------------------------------------

out=$(ark_send '{"destination":"bc1qnotark","amount":500}')
check "non-Ark destination is refused" "jqcheck '${out}' '.error.code == -5'"

out=$(ark_send '{"destination":"'${DEST}'","amount":"12.5"}')
check "non-integer amount is refused" "jqcheck '${out}' '.error.code == -32602'"

out=$(ark_send '{"destination":"'${DEST}'","amount":0}')
check "zero amount is refused before barkd is called" \
  "jqcheck '${out}' '.error.code == -32602' && ! grep -q 'POST /wallet/send' '${BARKD_LOG}'"

CONNECTED=false
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "server not connected is refused before anything is sent" \
  "jqcheck '${out}' '.error.code == -32003' && ! grep -q 'POST /wallet/send' '${BARKD_LOG}'"
CONNECTED=true

: > "${SQL_LOG}"
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "successful send is accepted with the movement made after it, not an older one" \
  "jqcheck '${out}' '.status == \"accepted\" and .movementId == 6 and .details.destination == \"${DEST}\" and .details.amount_sat == 500'"
check "successful send caches its matched movement in ark_movement" \
  "grep -Fq 'INSERT INTO ark_movement' '${SQL_LOG}' && grep -Fxq 'movement=6' '${SQL_LOG}'"
check "send without eventMessage publishes nothing" "! grep -q '^ark_send' '${MQTT_LOG}'"

: > "${BARKD_LOG}"
out=$(ark_send '{"destination":"'${DEST}'","amount":500,"eventMessage":"ZXZlbnQ="}')
check "eventMessage is published with the movement id" \
  "grep -q '^ark_send {\"destination\":\"${DEST}\",\"amount_sat\":500,\"movementId\":6,\"eventMessage\":\"ZXZlbnQ=\"}$' '${MQTT_LOG}'"

: > "${BARKD_LOG}"
NEW_MOVEMENTS=',{"id":7,"status":"successful","sent_to":[{"destination":{"type":"ark","value":"'${DEST}'"},"amount_sat":500}]}'
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "two look-alike movements after the send leave movementId null" \
  "jqcheck '${out}' '.status == \"accepted\" and .movementId == null'"
NEW_MOVEMENTS=

: > "${BARKD_LOG}"
BARKD_MODE=no_history
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "history unavailable prevents a send that cannot be reconciled" \
  "jqcheck '${out}' '.error.code == -32001' && ! grep -q 'POST /wallet/send' '${BARKD_LOG}'"

: > "${BARKD_LOG}"
BARKD_MODE=down
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "barkd unreachable before the send is refused" \
  "jqcheck '${out}' '.error.code == 1' && ! grep -q 'POST /wallet/send' '${BARKD_LOG}'"

BARKD_MODE=down_after
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "transport failure after the send reports the outcome unknown" "jqcheck '${out}' '.error.code == -32001'"

BARKD_MODE=refused
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "barkd refusal is reported with its status and message" \
  "jqcheck '${out}' '.error.code == 409 and (.error.message | startswith(\"Insufficient money available\"))'"
check "insufficient funds is published like spend does" \
  "grep -q '^insufficientfunds {\"method\":\"ark_send\",\"error\":\"Insufficient money available' '${MQTT_LOG}'"

BARKD_MODE=ok
: > "${BARKD_LOG}"
LOCK_READ_ONCE=true
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "a database lock on a read is retried" \
  "jqcheck '${out}' '.status == \"accepted\"' && [ \"\$(grep -c '^GET /wallet/connected' '${BARKD_LOG}')\" -eq 2 ]"
LOCK_READ_ONCE=

: > "${BARKD_LOG}"
LOCK_SEND_ONCE=uncommitted
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "a locked send without a movement stays uncertain and is not resubmitted" \
  "jqcheck '${out}' '.error.code == -32001 and (.error.message | contains(\"outcome unknown\"))' && [ \"\$(grep -c '^POST /wallet/send' '${BARKD_LOG}')\" -eq 1 ]"
rm "${BARKD_LOG}.send-lock"

: > "${BARKD_LOG}"
LOCK_SEND_ONCE=recorded
out=$(ark_send '{"destination":"'${DEST}'","amount":500}')
check "a movement after a locked send prevents a second payment" \
  "jqcheck '${out}' '.error.code == -32001' && [ \"\$(grep -c '^POST /wallet/send' '${BARKD_LOG}')\" -eq 1 ]"
LOCK_SEND_ONCE=
rm "${BARKD_LOG}.send-lock" "${BARKD_LOG}.read-lock"

# --- ark_board ---------------------------------------------------------------

BARKD_MODE=ok
: > "${BARKD_LOG}"
: > "${SQL_LOG}"
out=$(ark_board '{"amount":1000,"label":"topup-1","callbackURL":"http://app/job?x=1|2"}')
check "board records the job before barkd is called" \
  "jqcheck '${out}' '.id == 9 and .txid == \"txid-b\" and .vtxos == [\"v1\"] and .movementId == 14' &&
   [ \"\$(grep -n '^INSERT INTO ark_job' '${SQL_LOG}' | cut -d: -f1)\" -lt \"\$(grep -n '^barkd POST /boards/board-amount$' '${SQL_LOG}' | cut -d: -f1)\" ]"
check "board records the history floor and wallet generation with the job" \
  "grep -Fq \"VALUES ('board', 'topup-1', 'http://app/job?x=1|2', '[]', 5, '', 'pending') ON CONFLICT DO NOTHING RETURNING id\" '${SQL_LOG}'"
check "board binds the funding txid, VTXOs and movement ID" \
  "grep -Fq \"UPDATE ark_job SET txid='txid-b', vtxos='[\\\"v1\\\"]', movement_id=COALESCE(14, movement_id) WHERE id=9\" '${SQL_LOG}'"

: > "${BARKD_LOG}"
out=$(ark_board_funding_address '{"lifetime_blocks":288}')
check "ark_board_funding_address proxies lifetime_blocks to /boards/funding-address" \
  "jqcheck '${out}' '.address == \"bcrt1pboardaddr\" and .expiry_height == 6800 and .funding.expiry_height == 6800' &&
   grep -q '^POST /boards/funding-address$' '${BARKD_LOG}'"

out=$(ark_board_funding_address '{"lifetime_blocks":288,"expiry_height":7000}')
check "ark_board_funding_address rejects both lifetime_blocks and expiry_height" \
  "jqcheck '${out}' '.error.code == -32602'"

: > "${BARKD_LOG}"
: > "${SQL_LOG}"
out=$(ark_board '{"psbt":"cHNidP8BAQ==","funding":{"address":"bcrt1pboardaddr","expiry_height":6800},"label":"decoy-board-1"}')
check "ark_board psbt mode posts to /boards/board-psbt and returns amount_sat" \
  "jqcheck '${out}' '.id == 9 and .txid == \"txid-psbt\" and .vtxos == [\"v-psbt\"] and .movementId == 19 and .amount_sat == 49700' &&
   grep -q '^POST /boards/board-psbt$' '${BARKD_LOG}'"

out=$(ark_board '{"psbt":"cHNidP8BAQ==","label":"decoy-board-bad"}')
check "ark_board psbt mode requires funding session object" \
  "jqcheck '${out}' '.error.code == -32602'"

out=$(ark_board '{"psbt":"cHNidP8BAQ==","funding":{"address":"bcrt1pboardaddr"},"amount":1000,"label":"decoy-board-both"}')
check "ark_board rejects combining psbt and amount" \
  "jqcheck '${out}' '.error.code == -32602'"

: > "${BARKD_LOG}"
out=$(ark_board '{"amount":1000,"label":"dupjob"}')
check "retry of the same board label returns the completed original job" \
  "jqcheck '${out}' '.id == 29 and .label == \"dupjob\" and .status == \"successful\" and .movementId == 23 and .vtxos == [\"existing-vtxo\"]' &&
   [ ! -s '${BARKD_LOG}' ]"

out=$(ark_offboard '{"vtxos":["original-vtxo"],"label":"dupjob"}')
check "an offboard cannot reuse a board label" \
  "jqcheck '${out}' '.error.code == -32000' && [ ! -s '${BARKD_LOG}' ]"

: > "${SQL_LOG}"
BARKD_MODE=refused
out=$(ark_board '{"amount":1000,"label":"topup-2"}')
check "definitive board refusal records the failure" \
  "jqcheck '${out}' '.error.code == 422' && grep -Fq \"UPDATE ark_job SET status='failed', error='insufficient funds' WHERE id=9 AND status='pending'\" '${SQL_LOG}'"

: > "${SQL_LOG}"
: > "${BARKD_LOG}"
BARKD_MODE=down
out=$(ark_board '{"amount":1000,"label":"topup-no-history"}')
check "board without wallet history is refused before anything is recorded" \
  "jqcheck '${out}' '.error.code == -32001' && ! grep -q '^POST' '${BARKD_LOG}' && ! grep -q 'INSERT INTO ark_job' '${SQL_LOG}'"

: > "${SQL_LOG}"
: > "${BARKD_LOG}"
BARKD_MODE=down_after
out=$(ark_board '{"amount":1000,"label":"topup-timeout"}')
check "board transport timeout keeps the original label pending" \
  "jqcheck '${out}' '.id == 9 and .label == \"topup-timeout\" and .status == \"pending\" and .error.code == -32001' &&
   [ \"\$(grep -c '^POST /boards/board-amount$' '${BARKD_LOG}')\" -eq 1 ] &&
   ! grep -q 'UPDATE ark_job' '${SQL_LOG}'"

: > "${SQL_LOG}"
: > "${BARKD_LOG}"
BARKD_MODE=server_error_after
out=$(ark_offboard '{"vtxos":["original-vtxo"],"label":"exit-server-error"}')
check "offboard HTTP 503 keeps the original label pending" \
  "jqcheck '${out}' '.id == 9 and .label == \"exit-server-error\" and .status == \"pending\" and .error.code == -32001' &&
   [ \"\$(grep -c '^POST /wallet/offboard/vtxos$' '${BARKD_LOG}')\" -eq 1 ] &&
   ! grep -q 'UPDATE ark_job' '${SQL_LOG}'"

BARKD_MODE=ok
: > "${BARKD_LOG}"
SQL_MODE=fail_insert
out=$(ark_board '{"amount":1000,"label":"topup-no-insert"}')
check "failed job insertion prevents submission" \
  "jqcheck '${out}' '.error.code == -32002' && ! grep -q '^POST' '${BARKD_LOG}'"

SQL_MODE=fail_update
out=$(ark_offboard '{"vtxos":["original-vtxo"],"label":"exit-no-binding"}')
check "failed receipt binding reports the active offboard pending" \
  "jqcheck '${out}' '.id == 9 and .label == \"exit-no-binding\" and .status == \"pending\" and .error.code == -32001' &&
   [ \"\$(grep -c '^POST /wallet/offboard/vtxos$' '${BARKD_LOG}')\" -eq 1 ]"
SQL_MODE=ok

: > "${SQL_LOG}"
: > "${BARKD_LOG}"
out=$(ark_board '{"amount":1000,"label":"topup-busy"}')
check "a board is refused while another board has no movement" \
  "jqcheck '${out}' '.error.code == -32000 and .error.data.label == \"topup-lost\"' && ! grep -q '^POST' '${BARKD_LOG}'"

: > "${SQL_LOG}"
: > "${BARKD_LOG}"
out=$(ark_offboard '{"vtxos":["BB:1","aa:0","aa:0"],"label":"exit-list"}')
check "offboard VTXOs are recorded and sent as one normalized list" \
  "grep -Fq \"VALUES ('offboard', 'exit-list', NULL, '[\\\"aa:0\\\",\\\"bb:1\\\"]', 5, '', 'pending')\" '${SQL_LOG}' &&
   grep -Fxq 'body {\"address\":null,\"vtxos\":[\"aa:0\",\"bb:1\"]}' '${BARKD_LOG}'"

out=$(ark_offboard '{"vtxos":["aa:0",7],"label":"exit-bad"}')
check "offboard refuses a VTXO list with a non-string entry" "jqcheck '${out}' '.error.code == -32602'"

: > "${SQL_LOG}"
: > "${BARKD_LOG}"
VTXOS='[{"id":"CC:2","state":{"type":"spendable"}},{"id":"dd:3","state":{"type":"locked"}},{"id":"ee:4","state":{"type":"spendable"}}]'
out=$(ark_offboard '{"all":true,"address":"tb1qexit","label":"exit-all"}')
check "offboarding all names the spendable VTXOs before barkd is called" \
  "jqcheck '${out}' '.status == \"pending\" and .movementId == 15' &&
   grep -Fq \"VALUES ('offboard', 'exit-all', NULL, '[\\\"cc:2\\\",\\\"ee:4\\\"]', 5, '', 'pending')\" '${SQL_LOG}' &&
   grep -Fxq 'POST /wallet/offboard/vtxos' '${BARKD_LOG}' && ! grep -q 'offboard/all' '${BARKD_LOG}' &&
   grep -Fxq 'body {\"address\":\"tb1qexit\",\"vtxos\":[\"cc:2\",\"ee:4\"]}' '${BARKD_LOG}'"

: > "${BARKD_LOG}"
VTXOS='[{"id":"dd:3","state":{"type":"locked"}}]'
out=$(ark_offboard '{"all":true,"label":"exit-nothing"}')
check "offboarding all with nothing spendable sends nothing" \
  "jqcheck '${out}' '.error.code == -32602' && ! grep -q '^POST' '${BARKD_LOG}'"
VTXOS=

# --- ark_watch ---------------------------------------------------------------

: > "${SQL_LOG}"
out=$(ark_watchrequest '{"address":"t'${DEST}'","callbackURL":"http://app/cb","label":"o-1","eventMessage":"ZQ==","expectedAmount":100}')
check "watch is inserted and echoed" \
  "jqcheck '${out}' '.id == 7 and .inserted == true and .expectedAmount == 100 and .eventMessage == \"ZQ==\"'"
check "watch binds the address and callback for the upsert" \
  "grep -Fq \"VALUES (:'address', true, NULLIF(:'callback', '')\" '${SQL_LOG}' &&
   grep -Fq \"ON CONFLICT (address, COALESCE(callback_url, '')) DO UPDATE SET\" '${SQL_LOG}' &&
   grep -Fxq 'address=t${DEST}' '${SQL_LOG}' && grep -Fxq 'callback=http://app/cb' '${SQL_LOG}'"

: > "${SQL_LOG}"
out=$(ark_watchrequest '{"address":"1BitcoinAddress","callbackURL":"http://app/cb"}')
check "watch refuses a non-Ark address before SQL" \
  "jqcheck '${out}' '.error.code == -5' && [ ! -s '${SQL_LOG}' ]"

newline_request=$(jq -cn --arg address "t${DEST}" '{address: ($address + "\n")}')
out=$(ark_watchrequest "${newline_request}")
check "watch refuses a trailing newline before SQL" \
  "jqcheck '${out}' '.error.code == -5' && [ ! -s '${SQL_LOG}' ]"

with_extra_line="t${DEST}
extra-line"
out=$(ark_unwatchrequest "" "${with_extra_line}" "")
check "unwatch refuses a multiline address before SQL" \
  "jqcheck '${out}' '.error.code == -5' && [ ! -s '${SQL_LOG}' ]"

out=$(ark_unwatchrequest "" "t${DEST}" "http://app/cb")
check "unwatch by address binds the address and callback" \
  "jqcheck '${out}' '.address == \"t${DEST}\" and .callbackURL == \"http://app/cb\"' &&
   grep -Fq \"WHERE address=:'address'\" '${SQL_LOG}' &&
   grep -Fq \"callback_url=:'callback'\" '${SQL_LOG}' &&
   grep -Fxq 'address=t${DEST}' '${SQL_LOG}' && grep -Fxq 'callback=http://app/cb' '${SQL_LOG}'"

out=$(ark_unwatchrequest "12" "" "")
check "unwatch by id binds the numeric id" \
  "jqcheck '${out}' '.id == 12' && grep -Fq \"WHERE id=:'id'::integer\" '${SQL_LOG}' && grep -Fxq 'id=12' '${SQL_LOG}'"

: > "${SQL_LOG}"
out=$(ark_unwatchrequest "not-an-id" "" "")
check "unwatch refuses a non-integer id before SQL" \
  "jqcheck '${out}' '.error.code == -32602' && [ ! -s '${SQL_LOG}' ]"

SQL_MODE=fail_watch
watch_rc=0
out=$(ark_watchrequest '{"address":"t'${DEST}'"}') || watch_rc=$?
check "failed watch insert cannot report success" \
  "[ '${watch_rc}' -ne 0 ] && jqcheck '${out}' '.id == null and .inserted == false'"
SQL_MODE=ok

# --- callbackURL SSRF / injection validation & uppercase normalization -------

: > "${SQL_LOG}"
for bad_cb in 'http://proxy:8888/ark_send' 'http://barkd:3000/api/v1/wallet/send' 'http://localhost:8000/cb' 'http://127.0.0.1:8888/cb' 'ftp://app/cb' '--next http://proxy:8888/ark_send' 'http://app/cb" -X POST'; do
  out=$(ark_watchrequest "$(jq -cn --arg a "t${DEST}" --arg cb "${bad_cb}" '{address: $a, callbackURL: $cb}')")
  check "ark_watch rejects unsafe callbackURL: ${bad_cb}" \
    "jqcheck '${out}' '.error.code == -32602' && [ ! -s '${SQL_LOG}' ]"
done

UPPER_DEST=$(printf 't%s' "${DEST}" | tr 'a-z' 'A-Z')
out=$(ark_watchrequest "{\"address\":\"${UPPER_DEST}\",\"callbackURL\":\"http://app/cb\"}")
check "ark_watch accepts uppercase QR Ark address and normalizes to lowercase" \
  "jqcheck '${out}' '.inserted == true and .address == \"t${DEST}\"' && grep -Fxq 'address=t${DEST}' '${SQL_LOG}'"

# --- ark_validateaddress (real Scuttle 1.0.0 Bech32m test vector) ------------

VEC_SRV="03d2e3205d9fd8fb2d441e9c3aa5e28ac895f7aae68c209ae918e2750861e8ffc1"
VEC_ADDR="ark1pndckx4ezqqp4cn00sj5cswh7vrhh9vm647qr3ht5a57s4vdp7vrpptxv66x3ehfzqyp4cn00sj5cswh7vrhh9vm647qr3ht5a57s4vdp7vrpptxv66x3ehgjdr0q7"
VEC_ADDR_UPPER=$(printf '%s' "${VEC_ADDR}" | tr 'a-z' 'A-Z')
VEC_ADDR_BADCHK="${VEC_ADDR%?}8"
VEC_ADDR_MIXED="Ark1${VEC_ADDR#ark1}"
VEC_ADDR_ARKADE="ark1q${VEC_ADDR#ark1p}"

(
  ARK_NET=bitcoin
  ARK_PUB=${VEC_SRV}
  barkd_call() {
    rm -f "$(barkd_http_code_file)"
    case "${2}" in
      /wallet/ark-info)
        [ -z "${INFO_DOWN:-}" ] || return 1
        printf '{"network":"%s","server_pubkey":"%s"}' "${ARK_NET}" "${ARK_PUB}"
        return 0 ;;
      *) return 1 ;;
    esac
  }
  out=$(ark_validateaddress "{\"address\":\"${VEC_ADDR}\"}")
  check "ark_validateaddress accepts valid mainnet Scuttle address (POST JSON)" \
    "jqcheck '${out}' '.isvalid == true and .network == \"bitcoin\" and .address == \"${VEC_ADDR}\"'"
  out=$(ark_validateaddress "${VEC_ADDR_UPPER}")
  check "ark_validateaddress accepts valid uppercase QR address (GET) and normalizes" \
    "jqcheck '${out}' '.isvalid == true and .address == \"${VEC_ADDR}\"'"
  out=$(ark_validateaddress "{\"address\":\"${VEC_ADDR_BADCHK}\"}")
  check "ark_validateaddress rejects tampered Bech32m checksum" "jqcheck '${out}' '.isvalid == false'"
  out=$(ark_validateaddress "{\"address\":\"${VEC_ADDR_MIXED}\"}")
  check "ark_validateaddress rejects mixed-case Bech32m" "jqcheck '${out}' '.isvalid == false'"
  out=$(ark_validateaddress "{\"address\":\"${VEC_ADDR_ARKADE}\"}")
  check "ark_validateaddress rejects Arkade v0 address" "jqcheck '${out}' '.isvalid == false'"
  ARK_NET=regtest
  out=$(ark_validateaddress "{\"address\":\"${VEC_ADDR}\"}")
  check "ark_validateaddress rejects mainnet address on regtest server" "jqcheck '${out}' '.isvalid == false'"
  ARK_NET=bitcoin
  ARK_PUB="020000000000000000000000000000000000000000000000000000000000000001"
  out=$(ark_validateaddress "{\"address\":\"${VEC_ADDR}\"}")
  check "ark_validateaddress rejects address belonging to a different Ark server" "jqcheck '${out}' '.isvalid == false'"
  INFO_DOWN=1
  rc=0
  out=$(ark_validateaddress "{\"address\":\"${VEC_ADDR}\"}") || rc=$?
  check "ark_validateaddress returns error (not isvalid=false) when barkd is unreachable" \
    "[ '${rc}' -ne 0 ] && jqcheck '${out}' '.error.code == 1'"
  exit ${fail}
) || fail=1

# --- ark_offboardfee & ark_refresh -------------------------------------------

(
  barkd_call() {
    rm -f "$(barkd_http_code_file)"
    printf '%s %s\n' "${1}" "${2}" >> "${BARKD_LOG}"
    [ -n "${3:-}" ] && printf 'body %s\n' "${3}" >> "${BARKD_LOG}"
    case "${2}" in
      /fees/offboard)
        echo '{"gross_amount_sat":200000,"fee_sat":1200,"net_amount_sat":198800,"vtxos_spent":["aa:0"]}'
        return 0 ;;
      /wallet/refresh/delegated/vtxos)
        if [ "${REFRESH_MODE:-ok}" = "refused500" ]; then
          printf 500 > "$(barkd_http_code_file)"
          echo '{"message":"Failed to store round participation: VTXO not spendable"}'
          return 2
        elif [ "${REFRESH_MODE:-ok}" = "unknown500" ]; then
          printf 500 > "$(barkd_http_code_file)"
          echo '{"message":"error submitting round participation to server: transport timeout"}'
          return 2
        fi
        echo '{"id":4,"status":{"type":"pending"},"state":"delegated-pending","participation":{"inputs":["aa:0","bb:1"],"outputs":[]},"funding_txid":null}'
        return 0 ;;
      /history)
        if grep -q '^POST /wallet/refresh/delegated/vtxos$' "${BARKD_LOG}"; then
          echo '[{"id":5,"status":"successful"},{"id":16,"status":"pending","subsystem":{"name":"bark.round","kind":"refresh"},"input_vtxos":["aa:0","bb:1"]}]'
        else
          echo '[{"id":5,"status":"successful"}]'
        fi
        return 0 ;;
      *) return 1 ;;
    esac
  }
  : > "${BARKD_LOG}"
  out=$(ark_offboardfee '{"address":"bcrt1qdest","vtxos":["AA:0","aa:0"]}')
  check "ark_offboardfee proxies normalized VTXOs to /fees/offboard" \
    "jqcheck '${out}' '.gross_amount_sat == 200000 and .fee_sat == 1200 and .net_amount_sat == 198800' &&
     grep -Fxq 'body {\"address\":\"bcrt1qdest\",\"vtxos\":[\"aa:0\"]}' '${BARKD_LOG}'"
  out=$(ark_offboardfee '{"address":"bcrt1qdest","vtxos":[]}')
  check "ark_offboardfee refuses empty VTXOs" "jqcheck '${out}' '.error.code == -32602'"

  : > "${BARKD_LOG}"
  : > "${SQL_LOG}"
  out=$(ark_refresh '{"vtxos":["AA:0"],"label":"ref-1","callbackURL":"http://app/ref"}')
  check "ark_refresh records job, posts delegated refresh, and binds superset movement" \
    "jqcheck '${out}' '.id == 9 and .kind == \"refresh\" and .status == \"pending\" and .movementId == 16 and .vtxos == [\"aa:0\"]' &&
     grep -Fq \"VALUES ('refresh', 'ref-1', 'http://app/ref', '[\\\"aa:0\\\"]', 5, '', 'pending')\" '${SQL_LOG}' &&
     grep -Fxq 'POST /wallet/refresh/delegated/vtxos' '${BARKD_LOG}'"

  : > "${SQL_LOG}"
  REFRESH_MODE=refused500
  out=$(ark_refresh '{"vtxos":["AA:0"],"label":"ref-500-refused"}')
  check "ark_refresh marks deterministic HTTP 500 refusal failed" \
    "jqcheck '${out}' '.error.code == 500' && grep -Fq \"UPDATE ark_job SET status='failed'\" '${SQL_LOG}'"

  : > "${SQL_LOG}"
  REFRESH_MODE=unknown500
  out=$(ark_refresh '{"vtxos":["AA:0"],"label":"ref-500-unknown"}')
  check "ark_refresh keeps transport HTTP 500 outcome unknown (pending)" \
    "jqcheck '${out}' '.status == \"pending\" and .error.code == -32001' && ! grep -q \"UPDATE ark_job SET status='failed'\" '${SQL_LOG}'"
  exit ${fail}
) || fail=1

# --- ark_url_decode, sql.sh dash backslash safety, notify.sh non-wrap --------

check "ark_url_decode decodes percent-encoded labels" \
  "[ \"\$(ark_url_decode 'ark-treasury%2F12%20a')\" = 'ark-treasury/12 a' ] && ! ark_url_decode 'bad%00null'"

(
  . ./sql.sh
  psql() { printf '%s' '{"label":"a\\nb\\tc"}'; }
  out=$(sql "SELECT 1")
  check "sql.sh preserves JSON backslash escapes under dash" \
    "[ \"\$(printf '%s' '${out}' | jq -r '.label')\" = 'a\nb\tc' ]"
  exit ${fail}
) || fail=1

(
  . ./notify.sh
  mosquitto_rr() {
    # Verify payload is valid JSON even with quotes in URL and test HTTP 512 non-wrap
    printf '%s' "$*" | grep -Fq 'cmd' || return 1
    echo '{"curl_code":0,"http_code":512,"body":""}'
    return 0
  }
  rc=0
  notify_web 'http://app/cb?q="1"' '{"ok":true}' > /dev/null || rc=$?
  check "notify_web returns non-zero on HTTP 512 (no mod-256 wrap to 0)" "[ '${rc}' -ne 0 ]"
  mosquitto_rr() { echo ''; return 1; }
  rc=0
  notify_web 'http://app/cb' '{"ok":true}' > /dev/null 2>&1 || rc=$?
  check "notify_web handles empty timeout reply cleanly without dash error" "[ '${rc}' -ne 0 ]"
  exit ${fail}
) || fail=1

# --- Large payload stdin transport (avoid Linux ARG_MAX / MAX_ARG_STRLEN) ----

(
  ARG_TMP=$(mktemp -d)
  trap 'rm -rf "${ARG_TMP}"' EXIT
  mkdir -p "${ARG_TMP}/bin"
  cat > "${ARG_TMP}/bin/curl" <<'MOCK'
#!/bin/sh
body=$(cat)
len=${#body}
for arg in "$@"; do
  if [ "${#arg}" -gt 1024 ]; then
    echo "large arg passed on argv (${#arg} bytes)" >&2
    exit 99
  fi
done
case "$*" in
  *'-w'*) printf '{"ok":true,"bytes":%s}\n200' "${len}" ;;
  *) printf '{"result":{"bytes":%s},"error":null}\n' "${len}" ;;
esac
MOCK
  chmod +x "${ARG_TMP}/bin/curl"
  PATH="${ARG_TMP}/bin:${PATH}"
  TRACING=""
  BARKD_URL="http://barkd.test"
  BARKD_TOKEN_FILE="${ARG_TMP}/token"
  BARKD_CURL_CFG="${ARG_TMP}/curl.cfg"
  ARK_LOCK_DIR="${ARG_TMP}"
  printf 'tok123' > "${BARKD_TOKEN_FILE}"
  . ./sendtobitcoinnode.sh
  . ./sendtoelementsnode.sh
  . ./sendtobarkd.sh

  # Build >260 KiB JSON payload (>128 KiB Linux MAX_ARG_STRLEN) in pure POSIX sh
  pad="aaaaaaaaaaaaaaaa"
  i=0
  while [ "${i}" -lt 14 ]; do
    pad="${pad}${pad}"
    i=$((i + 1))
  done
  big="{\"method\":\"createrawtransaction\",\"params\":[\"${pad}\"]}"
  biglen=${#big}

  res_btc=$(send_to_bitcoin_node "http://btc.test" "/dev/null" "${big}")
  check "send_to_bitcoin_node streams >256KiB payload via stdin (no ARG_MAX)" \
    "jqcheck '${res_btc}' '.result.bytes == ${biglen}'"

  res_el=$(send_to_elements_node "http://el.test" "/dev/null" "${big}")
  check "send_to_elements_node streams >256KiB payload via stdin (no ARG_MAX)" \
    "jqcheck '${res_el}' '.result.bytes == ${biglen}'"

  res_bark=$(barkd_call POST /wallet/refresh/delegated/vtxos "${big}")
  check "barkd_call streams >256KiB payload via stdin (no ARG_MAX)" \
    "jqcheck '${res_bark}' '.bytes == ${biglen}'"

  # Verify confirmation.sh accepts >200KiB base64 walletnotify payload over stdin ("-")
  . ./confirmation.sh
  sql() { printf '%s\n' "$1" > "${ARG_TMP}/conf_sql.txt"; printf ''; }
  do_callbacks() { :; }
  big_tx="{\"txid\":\"deadbeef\",\"details\":[{\"address\":\"bcrt1qtestaddr\"}],\"hex\":\"${pad}\"}"
  out_conf=$(printf '%s' "${big_tx}" | base64 | tr -d '\n' | confirmation - true)
  check "confirmation streams >256KiB base64 walletnotify via stdin (no ARG_MAX)" \
    "jqcheck '${out_conf}' '.result == \"confirmed\"' && grep -Fq \"'bcrt1qtestaddr'\" '${ARG_TMP}/conf_sql.txt'"
  exit ${fail}
) || fail=1

exit ${fail}
