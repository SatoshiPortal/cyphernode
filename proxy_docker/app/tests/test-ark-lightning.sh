#!/bin/sh
#
# Unit test for ark_lnpay, ark_lncreateinvoice and the Lightning movement and
# callback handling with stubbed barkd, CLN, PostgreSQL, broker and notifier.
# Runs anywhere with sh, jq and flock.
#
#   cd proxy_docker/app/script && sh ../tests/test-ark-lightning.sh
#
# ARK_LNPAY_WAIT and ARK_LNPAY_POLL shorten ark_lnpay's 85 second wait and
# 2 second poll interval.

set -u

SQL_LOG=$(mktemp)
BARKD_LOG=$(mktemp)
MQTT_LOG=$(mktemp)
NOTIFY_LOG=$(mktemp)
CLN_LOG=$(mktemp)
STATE=$(mktemp -d)
trap 'rm -rf "${SQL_LOG}" "${BARKD_LOG}" "${MQTT_LOG}" "${NOTIFY_LOG}" "${CLN_LOG}" "${STATE}"' EXIT

TRACING=
BARKD_URL=stub
BARKD_CURL_CFG=/dev/null
BARKD_TOKEN_FILE=/dev/null
ARK_SERVER_PUBKEY_CACHE="${STATE}/server_pubkey"
ARK_LOCK_DIR=${STATE}
TOR_ADDR_WATCH_WEBHOOKS=
TOR_TXID_WATCH_WEBHOOKS=
FEATURE_LIGHTNING=false
ARK_LNPAY_WAIT=0
ARK_LNPAY_POLL=0

. ./ark_manage_missed.sh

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
reset() {
  : > "${SQL_LOG}"; : > "${BARKD_LOG}"; : > "${MQTT_LOG}"; : > "${NOTIFY_LOG}"; : > "${CLN_LOG}"
  rm -rf "${STATE}"/*
}

# --- fixtures ----------------------------------------------------------------

# 1000 sat invoice; NOAMOUNT has no amount in its human-readable part.
INV=lntbs10u1p4wu9mgsp5sttz4ch4g63vsxqexnk6wdstdshtzcq7ejsp5lvuh0pr6rktwvlqpp5fz435ku0s38g33eyxhkrgq0kvh6jggfpzr22ht63gw24glaee4sqdqjwd5xzur9yp3ksetrdvxqy9gcqcqzgq9qyysgqa9h8w68vprnrv7edfw57y94taa4zp75sxd995syfpetzmna7zkh826270vmkkpcar8a3e5zna57v239nh7fs5g6j7ngzqx6km69lhtgp8cpvee
NOAMOUNT=lntbs1pzry9x8gf2tvdw0s3jn54khce6mua7lqpzry9x8gf2tvdw0s3jn54khce6mua7l
HASH=48ab1a5b8f844e88c72435ec3401f665f524212110d4abaf514395547fb9cd60
PRE=6ef6b49d343f350e85ee67520ab71af93a87a7a98c9ad6080e0b8e14600a0556

send_movement() {
  printf '{"id":14,"status":"%s","subsystem":{"name":"bark.lightning_send","kind":"send"},"metadata":{"payment_hash":"%s","payment_preimage":%s,"htlc_vtxos":[]},"sent_to":[{"destination":{"type":"invoice","value":"%s"},"amount_sat":1000}],"received_on":[],"offchain_fee_sat":77,"effective_balance_sat":-1077,"input_vtxos":[],"output_vtxos":[],"exited_vtxos":[],"time":{}}' \
    "${1}" "${HASH}" "$([ "${1}" = "successful" ] && printf '"%s"' "${PRE}" || printf null)" "${INV}"
}
receive_movement='{"id":15,"status":"successful","subsystem":{"name":"bark.lightning_receive","kind":"receive"},"metadata":{"payment_hash":"'${HASH}'","payment_preimage":"'${PRE}'","htlc_vtxos":["v-htlc"]},"sent_to":[],"received_on":[{"destination":{"type":"invoice","value":"'${INV}'"},"amount_sat":30000}],"offchain_fee_sat":160,"effective_balance_sat":29840,"input_vtxos":[],"output_vtxos":["v-recv"],"exited_vtxos":[],"time":{}}'

# --- stubs -------------------------------------------------------------------

# The send movement shows up once /lightning/pay was called, with
# MOVEMENT_STATUS; PREPAID puts a successful one there from the start. The
# send state is PAID_AFTER polls of /lightning/sends away from paid.
BARKD_MODE=ok
MOVEMENT_STATUS=successful
PREPAID=
PAID_AFTER=1
barkd_call() {
  rm -f "$(barkd_http_code_file)"
  case "${2}" in
    /lightning/pay) [ -n "${PAY_SLEEP:-}" ] && sleep "${PAY_SLEEP}" ;;
    /history*) [ -n "${HISTORY_SLEEP:-}" ] && ! grep -q '^POST /lightning/pay' "${BARKD_LOG}" && sleep "${HISTORY_SLEEP}" ;;
  esac
  printf '%s %s %s\n' "${1}" "${2}" "${3:-}" >> "${BARKD_LOG}"
  if [ -n "${LOCK_PAY_ONCE:-}" ] && [ "${2}" = /lightning/pay ] && [ ! -e "${STATE}/pay-lock" ]; then
    touch "${STATE}/pay-lock"
    printf 409 > "$(barkd_http_code_file)"
    echo '{"message":"database is locked"}'
    return 2
  fi
  case "${BARKD_MODE}" in
    ok)
      case "${2}" in
        /wallet/connected) echo '{"connected":true}'; return 0 ;;
        /lightning/pay)
          grep -q "INSERT INTO ark_ln_send" "${SQL_LOG}" && printf 'ROW_BEFORE_POST\n' >> "${BARKD_LOG}"
          echo "{\"message\":\"Payment initiated successfully\",\"payment_hash\":\"${HASH}\"}"; return 0 ;;
        /lightning/sends/*)
          if [ -n "${PREPAID}" ] || [ "$(grep -c "^GET /lightning/sends/${HASH} " "${BARKD_LOG}")" -ge "${PAID_AFTER}" ] && [ "${MOVEMENT_STATUS}" = "successful" ]; then
            echo "{\"payment_hash\":\"${HASH}\",\"state\":\"paid\",\"invoice\":null,\"preimage\":\"${PRE}\"}"
          else
            echo "{\"payment_hash\":\"${HASH}\",\"state\":\"payment-initiated\",\"invoice\":\"${INV}\",\"preimage\":null}"
          fi
          return 0 ;;
        /history*)
          if [ -n "${PREPAID}" ]; then
            echo "[$(send_movement successful)]"
          elif [ -n "${OLD_FAILED:-}" ]; then
            echo "[$(send_movement failed)]"
          elif grep -q '^POST /lightning/pay' "${BARKD_LOG}" &&
               { [ "${LOCK_PAY_ONCE:-}" != uncommitted ] || [ "$(grep -c '^POST /lightning/pay' "${BARKD_LOG}")" -ge 2 ]; }; then
            echo "[$(send_movement "${MOVEMENT_STATUS}")]"
          else
            echo '[]'
          fi
          return 0 ;;
        /lightning/receives/invoice) echo "{\"invoice\":\"${INV}\"}"; return 0 ;;
        /lightning/receives/*) echo "{\"payment_hash\":\"${HASH}\",\"state\":\"awaiting-payment\",\"invoice\":\"${INV}\",\"amount_sat\":30000,\"htlc_vtxo_ids\":[]}"; return 0 ;;
      esac ;;
    down_after)
      case "${2}" in
        /wallet/connected) echo '{"connected":true}'; return 0 ;;
        /history*) echo '[]'; return 0 ;;
        /lightning/sends/*) printf '{"payment_hash":"%s"}' "${HASH}"; return 0 ;;
        *) rm -f "$(barkd_http_code_file)"; return 1 ;;
      esac ;;
    refused)
      case "${2}" in
        /wallet/connected) echo '{"connected":true}'; return 0 ;;
        /history*) echo '[]'; return 0 ;;
        /lightning/sends/*) printf '{"payment_hash":"%s"}' "${HASH}"; return 0 ;;
        /lightning/pay) printf 409 > "$(barkd_http_code_file)"; echo '{"message":"Insufficient money available. Needed 0.00001077 BTC but 0.00000500 BTC is available"}'; return 2 ;;
        *) printf 422 > "$(barkd_http_code_file)"; echo '{"message":"refused"}'; return 2 ;;
      esac ;;
  esac
}

# Invoice row 5 (label order-123) and send rows are kept as marker files so a
# second pass sees what the first one wrote.
sql() {
  printf '%s\n' "${1}" >> "${SQL_LOG}"
  case "${1}" in
    "INSERT INTO ark_ln_send "*) [ -n "${SQL_FAIL_SEND:-}" ] && return 1 ;;
  esac
  case "${1}" in
    "INSERT INTO ark_ln_invoice (label, amount_sat, description, callback_url, event_message, status) VALUES ('dup'"*) ;;
    "INSERT INTO ark_ln_invoice"*) printf '5' ;;
    "UPDATE ark_ln_invoice SET bolt11="*) [ -z "${SQL_FAIL_INVOICE:-}" ] && printf '5' ;;
    "INSERT INTO ark_ln_send "*)
      if [ ! -f "${STATE}/send_status" ] || { [ "$(cat "${STATE}/send_status")" = failed ] && [ -f "${STATE}/published" ]; }; then
        printf pending > "${STATE}/send_status"
        rm -f "${STATE}/published"
        printf '1'
      fi ;;
    "SELECT status FROM ark_ln_send "*) [ -f "${STATE}/send_status" ] && cat "${STATE}/send_status"; true ;;
    "UPDATE ark_ln_send SET status="*)
      if [ ! -f "${STATE}/send_status" ] || [ "$(cat "${STATE}/send_status")" = pending ]; then
        printf '%s' "${1}" | sed -n "s/.*SET status='\([^']*\)'.*/\1/p" > "${STATE}/send_status"
        printf '%s' "${1}" | sed -n "s/.*SET status='[^']*', movement_id=\([0-9][0-9]*\).*/\1/p" > "${STATE}/send_movement"
      fi ;;
    "SELECT row_to_json(t) FROM (SELECT id, payment_hash, movement_id, status, event_message FROM ark_ln_send"*)
      if [ -f "${STATE}/send_status" ] && [ ! -f "${STATE}/published" ] && [ -n "${SEND_EVENT:-}" ]; then
        local mv=null
        [ -s "${STATE}/send_movement" ] && mv=$(cat "${STATE}/send_movement")
        printf '{"id":1,"payment_hash":"%s","movement_id":%s,"status":"%s","event_message":"%s"}' \
          "${HASH}" "${mv}" "$(cat "${STATE}/send_status")" "${SEND_EVENT}"
      fi ;;
    "UPDATE ark_ln_send SET published=true WHERE id=1"*) touch "${STATE}/published" ;;
    "SELECT COALESCE(json_agg(DISTINCT movement_id)"*) printf '[]' ;;
    "SELECT COALESCE(MIN(history_floor), -1) FROM ark_job"*) printf '%s' -1 ;;
    "SELECT row_to_json(t) FROM (SELECT id, label, bolt11, payment_hash, callback_url, event_message, amount_sat, received_sat, fee_sat, movement_id FROM ark_ln_invoice WHERE NOT calledback"*)
      [ -f "${STATE}/calledback" ] || printf '{"id":5,"label":"order|123","bolt11":"%s","payment_hash":"%s","callback_url":"http://app/cb?a=1|2","event_message":"ZXZlbnQ=","amount_sat":30000,"received_sat":29840,"fee_sat":160,"movement_id":15}' "${INV}" "${HASH}" ;;
    "UPDATE ark_ln_invoice SET calledback=true, calledback_ts=CURRENT_TIMESTAMP WHERE id=5") touch "${STATE}/calledback" ;;
    "SELECT row_to_json(t) FROM (SELECT id, label, bolt11, payment_hash, amount_sat, description, expires_at, callback_url, event_message, status, movement_id, received_sat, fee_sat, calledback FROM ark_ln_invoice WHERE label='db-err'"*)
      return 1 ;;
    "SELECT row_to_json(t) FROM (SELECT id, label, bolt11, payment_hash, amount_sat, description, expires_at, callback_url, event_message, status, movement_id, received_sat, fee_sat, calledback FROM ark_ln_invoice WHERE label='order-123'"*)
      printf '{"id":5,"label":"order-123","bolt11":"%s","payment_hash":"%s","amount_sat":30000,"description":"Bull order #123","expires_at":1762470000,"callback_url":"http://app/cb","event_message":"ZXZlbnQ=","status":"paid","movement_id":15,"received_sat":29840,"fee_sat":160,"calledback":true}' "${INV}" "${HASH}" ;;
    *) ;;
  esac
}

sql_params() {
  printf '%s\n' "$@" >> "${SQL_LOG}"
  case "${1}" in "SELECT payment_hash FROM ark_ln_send WHERE destination="*) printf '%s' "${HASH}" ;; esac
}

sql_stdin() {
  cat > /dev/null
}

mosquitto_pub() {
  printf '%s %s\n' "${4}" "${6}" >> "${MQTT_LOG}"
  if [ "${4}" = ark_lnpay ]; then
    [ "${7:-}" = -q ] && [ "${8:-}" = 1 ] || return 1
  fi
  [ -z "${MQTT_FAIL:-}" ]
}

NOTIFY_FAIL=
notify_web() {
  printf '%s %s\n' "${1}" "${2}" >> "${NOTIFY_LOG}"
  if [ -n "${NOTIFY_FAIL}" ]; then
    echo '{"curl_code":7,"http_code":0}'
    return 7
  fi
  echo '{"curl_code":0,"http_code":200}'
  return 0
}

# Cyphernode's CLN, used only when FEATURE_LIGHTNING is true.
CLN_AMOUNT=1000000
ln_call_lightningd() {
  printf '%s\n' "$*" >> "${CLN_LOG}"
  echo "{\"type\":\"bolt11 invoice\",\"valid\":true,\"currency\":\"tbs\",\"created_at\":1762400000,\"expiry\":900,\"payment_hash\":\"${HASH}\",\"amount_msat\":${CLN_AMOUNT},\"description\":\"order #1\"}"
}

# --- bolt11 amounts ----------------------------------------------------------

check "amount of a 10u invoice is 1000000 msat" "[ \"\$(ark_bolt11_amount_msat ${INV})\" = 1000000 ]"
check "amount-less invoice has no amount" "[ -z \"\$(ark_bolt11_amount_msat ${NOAMOUNT})\" ]"
check "m, n and p multipliers and whole bitcoins" \
  "[ \"\$(ark_bolt11_amount_msat lnbc20m1qqqq)\" = 2000000000 ] && [ \"\$(ark_bolt11_amount_msat lnbcrt2500n1qqqq)\" = 250000 ] && [ \"\$(ark_bolt11_amount_msat lntb100p1qqqq)\" = 10 ] && [ \"\$(ark_bolt11_amount_msat LNBC11QQQQ)\" = 100000000000 ]"
check "offers, lightning addresses and lnurls are not invoices" \
  "! ark_is_bolt11 lno1qqqq && ! ark_is_bolt11 user@domain.com && ! ark_is_bolt11 lnurl1qqqq && ark_is_bolt11 ${INV}"
check "bolt11 rejects embedded newlines, leading zeros, sub-msat p amounts, and overflow" \
  "! ark_is_bolt11 \"${INV}
extra\" && ! ark_is_bolt11 lnbc010u1qqqq && ! ark_bolt11_amount_msat lnbc010u1qqqq && ! ark_bolt11_amount_msat lntb15p1qqqq && ! ark_bolt11_amount_msat lnbc999999991qqqq"

( . ./paymentalist.sh
  send_to_paymentalist() { printf '%s' "${2}"; }
  payload=$(check_bolt11_mrh 'lnbc1"escaped' 'bitcoin')
  check "paymentalist request safely JSON-escapes the invoice and sends no ark_server_pubkey" \
    "[ \"\$(printf '%s' '${payload}' | jq -r '.invoice')\" = 'lnbc1\"escaped' ] && [ \"\$(printf '%s' '${payload}' | jq 'has(\"ark_server_pubkey\")')\" = false ]"
) || fail=1

# --- ark_lnpay ---------------------------------------------------------------

out=$(ark_lnpay '{"expected_msatoshi":"1000000"}')
check "pay without destination is refused" "jqcheck '${out}' '.error.code == -32602'"

out=$(ark_lnpay '{"destination":"'${INV}'","expected_msatoshi":"2000000"}')
check "amount mismatch is refused from the invoice itself, before barkd is called" \
  "jqcheck '${out}' '.error.code == -32602 and .error.data.invoice_msatoshi == 1000000' && ! grep -q 'POST /lightning/pay' '${BARKD_LOG}'"

out=$(ark_lnpay '{"destination":"'${NOAMOUNT}'"}')
check "amount-less invoice without expected_msatoshi is refused" "jqcheck '${out}' '.error.code == -32602'"

for destination in user@domain.com lno1qqqq lnurl1dp68gurn8ghj7um9; do
  out=$(ark_lnpay '{"destination":"'${destination}'","expected_msatoshi":"40000000"}')
  check "${destination} is refused before barkd is called: only BOLT11 invoices are paid" \
    "jqcheck '${out}' '.error.code == -32602 and .error.message == \"destination must be a BOLT11 invoice\"' && ! grep -q 'lightning/pay' '${BARKD_LOG}'"
done

out=$(ark_lnpay '{"destination":"'${NOAMOUNT}'","expected_msatoshi":"1500"}')
check "expected_msatoshi that is not whole satoshis is refused" "jqcheck '${out}' '.error.code == -32602'"

reset
SEND_EVENT=ZXZlbnQ=
PAID_AFTER=3
ARK_LNPAY_WAIT=5
out=$(ark_lnpay '{"bolt11":"'${INV}'","expected_msatoshi":"1000000","eventMessage":"ZXZlbnQ="}')
rc=$?
check "paid invoice is complete with the preimage, amounts and movement from history" \
  "[ ${rc} -eq 0 ] && jqcheck '${out}' '.status == \"complete\" and .payment_hash == \"${HASH}\" and .payment_preimage == \"${PRE}\" and .amount_msat == 1000000 and .amount_sent_msat == 1077000 and .movementId == 14 and .destination == \"${INV}\" and (.already_paid == null)'"
check "the invoice amount is not sent to barkd" "grep -q '^POST /lightning/pay {\"destination\":\"${INV}\"}$' '${BARKD_LOG}'"
check "the send state was polled until paid" "[ \"\$(grep -c '^GET /lightning/sends/${HASH}' '${BARKD_LOG}')\" -eq 3 ]"
check "without local CLN decode, barkd binds the invoice before submitting it" \
  "grep -q \"VALUES ('${HASH}', '${INV}', 'ZXZlbnQ=', 'pending', -1, '')\" '${SQL_LOG}' &&
   [ \"\$(grep -n \"^GET /lightning/sends/${INV} \" '${BARKD_LOG}' | head -1 | cut -d: -f1)\" -lt \"\$(grep -n '^POST /lightning/pay' '${BARKD_LOG}' | cut -d: -f1)\" ]"
ark_do_callbacks
check "the outcome is recorded and published once" \
  "grep -q \"UPDATE ark_ln_send SET status='complete', movement_id=14\" '${SQL_LOG}' && [ \"\$(grep -c '^ark_lnpay ' '${MQTT_LOG}')\" -eq 1 ] && grep -q '^ark_lnpay {\"payment_hash\":\"${HASH}\",\"movementId\":14,\"status\":\"complete\",\"eventMessage\":\"ZXZlbnQ=\"}$' '${MQTT_LOG}'"
ARK_LNPAY_WAIT=0
PAID_AFTER=1

reset
MOVEMENT_STATUS=pending
out=$(ark_lnpay '{"destination":"'${INV}'"}')
rc=$?
check "unresolved at the deadline is pending with the movement so far, nothing published" \
  "[ ${rc} -eq 0 ] && jqcheck '${out}' '.status == \"pending\" and .payment_hash == \"${HASH}\" and .payment_preimage == null and .amount_msat == 1000000 and .movementId == 14' && ! grep -q '^ark_lnpay' '${MQTT_LOG}' && ! grep -q 'published=true' '${SQL_LOG}'"

reset
MOVEMENT_STATUS=failed
out=$(ark_lnpay '{"destination":"'${INV}'","eventMessage":"ZXZlbnQ="}')
rc=$?
ark_do_callbacks
check "failed movement makes the payment failed and publishes it" \
  "[ ${rc} -eq 1 ] && jqcheck '${out}' '.status == \"failed\" and .movementId == 14' && grep -q '^ark_lnpay {\"payment_hash\":\"${HASH}\",\"movementId\":14,\"status\":\"failed\",\"eventMessage\":\"ZXZlbnQ=\"}$' '${MQTT_LOG}'"
MOVEMENT_STATUS=successful

reset
out=$(OLD_FAILED=1 ark_lnpay '{"destination":"'${INV}'"}')
check "a failed movement from a previous attempt cannot finish the retry" \
  "jqcheck '${out}' '.status == \"pending\" and .movementId == null' && grep -q \"'pending', 14, '')\" '${SQL_LOG}' && ! grep -q \"UPDATE ark_ln_send SET status='failed'\" '${SQL_LOG}'"

reset
out=$(ark_lnpay '{"destination":"'${NOAMOUNT}'","expected_msatoshi":"40000000"}')
check "amount-less invoice is paid for expected_msatoshi" \
  "jqcheck '${out}' '.status == \"complete\"' && grep -q '^POST /lightning/pay {\"destination\":\"${NOAMOUNT}\",\"amount_sat\":40000}$' '${BARKD_LOG}'"

reset
upper_invoice=$(printf '%s' "${INV}" | tr 'a-z' 'A-Z')
out=$(ark_lnpay "{\"destination\":\"${upper_invoice}\"}")
check "uppercase BOLT11 is normalized before barkd and history lookup" \
  "jqcheck '${out}' '.status == \"complete\" and .destination == \"${INV}\"' && grep -q '^POST /lightning/pay {\"destination\":\"${INV}\"}$' '${BARKD_LOG}'"

reset
PREPAID=1
out=$(ark_lnpay '{"destination":"'${INV}'","expected_msatoshi":"1000000"}')
rc=$?
check "already paid invoice is reported, not paid again" \
  "[ ${rc} -eq 0 ] && jqcheck '${out}' '.already_paid == true and .status == \"complete\" and .payment_hash == \"${HASH}\" and .movementId == 14' && ! grep -q 'POST /lightning/pay' '${BARKD_LOG}'"
PREPAID=

reset
FEATURE_LIGHTNING=true HISTORY_SLEEP=0.3 PAY_SLEEP=0.3
ark_lnpay "{\"destination\":\"${INV}\"}" > "${STATE}/first" &
first_pid=$!
ark_lnpay "{\"destination\":\"${INV}\"}" > "${STATE}/second" &
second_pid=$!
wait "${first_pid}"; wait "${second_pid}"
check "simultaneous payments of one invoice submit only once" \
  "[ \"\$(grep -c '^POST /lightning/pay' '${BARKD_LOG}')\" -eq 1 ]"
FEATURE_LIGHTNING=false HISTORY_SLEEP= PAY_SLEEP=

reset
BARKD_MODE=down_after
out=$(ark_lnpay '{"destination":"'${INV}'"}')
check "transport failure after the request reports the outcome unknown" "jqcheck '${out}' '.error.code == -32001'"

reset
BARKD_MODE=refused
out=$(ark_lnpay '{"destination":"'${INV}'"}')
check "insufficient funds is refused with barkd's message and published" \
  "jqcheck '${out}' '.error.code == 409 and (.error.message | startswith(\"Insufficient money available\"))' && grep -q '^insufficientfunds {\"method\":\"ark_lnpay\",\"error\":\"Insufficient money available' '${MQTT_LOG}'"
BARKD_MODE=ok

reset
LOCK_PAY_ONCE=uncommitted
out=$(ark_lnpay '{"destination":"'${INV}'"}')
check "a locked Lightning pay without a movement stays pending and is not resubmitted" \
  "jqcheck '${out}' '.error.code == -32001 and (.error.message | contains(\"outcome unknown\"))' && [ \"\$(grep -c '^POST /lightning/pay' '${BARKD_LOG}')\" -eq 1 ] && ! grep -q \"UPDATE ark_ln_send SET status='failed'\" '${SQL_LOG}'"

reset
LOCK_PAY_ONCE=recorded
out=$(ark_lnpay '{"destination":"'${INV}'"}')
check "a movement after a locked Lightning pay prevents a second payment" \
  "jqcheck '${out}' '.error.code == -32001' && [ \"\$(grep -c '^POST /lightning/pay' '${BARKD_LOG}')\" -eq 1 ]"
LOCK_PAY_ONCE=

# With Cyphernode's CLN: description check and payment hash before the call.
reset
FEATURE_LIGHTNING=true
out=$(ark_lnpay '{"destination":"'${INV}'","expected_description":"order #2"}')
check "description mismatch is refused with the CLN decode" \
  "jqcheck '${out}' '.error.code == -32602' && grep -q \"^decode ${INV}\" '${CLN_LOG}' && ! grep -q 'POST /lightning/pay' '${BARKD_LOG}'"

reset
SQL_FAIL_SEND=1
out=$(ark_lnpay '{"destination":"'${INV}'","eventMessage":"ZXZlbnQ="}')
rc=$?
check "failed pre-submission SQL insert prevents the Ark payment" \
  "[ ${rc} -eq 1 ] && jqcheck '${out}' '.error.code == -32002 and (.error.message | contains(\"nothing was sent\"))' && grep -q '^INSERT INTO ark_ln_send ' '${SQL_LOG}' && ! grep -q '^POST /lightning/pay' '${BARKD_LOG}'"
SQL_FAIL_SEND=

reset
FEATURE_LIGHTNING=false SQL_FAIL_SEND=1
out=$(ark_lnpay '{"destination":"'${INV}'","eventMessage":"ZXZlbnQ="}')
rc=$?
check "without CLN too, a failed insert of the payment row prevents the payment" \
  "[ ${rc} -eq 1 ] && jqcheck '${out}' '.error.code == -32002 and (.error.message | contains(\"nothing was sent\"))' && ! grep -q '^POST /lightning/pay' '${BARKD_LOG}'"
SQL_FAIL_SEND= FEATURE_LIGHTNING=true

reset
out=$(ark_lnpay '{"destination":"'${INV}'","expected_msatoshi":"1000000","expected_description":"order #1"}')
check "matching amount and description pay and look the invoice up by its hash" \
  "jqcheck '${out}' '.status == \"complete\" and .payment_hash == \"${HASH}\"' && grep -q 'POST /lightning/pay' '${BARKD_LOG}' && grep -q '^ROW_BEFORE_POST$' '${BARKD_LOG}'"
FEATURE_LIGHTNING=false

# --- ark_lncreateinvoice -----------------------------------------------------

reset
out=$(ark_lncreateinvoice '{"msatoshi":"30000000","label":"order-123","description":"Bull order #123","expiry":"900","callbackUrl":"http://app/cb","eventMessage":"ZXZlbnQ="}')
check "invoice is created and echoed with its payment hash from barkd" \
  "jqcheck '${out}' '.id == 5 and .label == \"order-123\" and .bolt11 == \"${INV}\" and .payment_hash == \"${HASH}\" and .msatoshi == 30000000 and .amount_msat == 30000000 and .status == \"unpaid\" and .callbackUrl == \"http://app/cb\" and (.expires_at > 1762400000)'"
check "the label is recorded before barkd is called" \
  "grep -n 'INSERT INTO ark_ln_invoice\|POST /lightning/receives/invoice' '${SQL_LOG}' '${BARKD_LOG}' | head -1 | grep -q 'INSERT'"
check "barkd gets the amount in satoshis, the description and the expiry" \
  "grep -q '^POST /lightning/receives/invoice {\"amount_sat\":30000,\"description\":\"Bull order #123\",\"expiry_secs\":900}$' '${BARKD_LOG}'"
check "the invoice and payment hash are stored" \
  "grep -q \"UPDATE ark_ln_invoice SET bolt11='${INV}', payment_hash='${HASH}', expires_at=[0-9]* WHERE id=5\" '${SQL_LOG}'"

out=$(SQL_FAIL_INVOICE=1 ark_lncreateinvoice '{"msatoshi":"30000000","label":"unbound"}')
check "a failed invoice update never returns a payable invoice" \
  "jqcheck '${out}' '.error.code == -32002 and .bolt11 == null'"
reset

out=$(ark_lncreateinvoice '{"msatoshi":"30000000","label":"dup"}')
check "duplicate label is refused and never reaches barkd" \
  "jqcheck '${out}' '.error.message == \"duplicate label\"' && ! grep -q 'POST /lightning/receives/invoice' '${BARKD_LOG}'"

out=$(ark_lncreateinvoice '{"msatoshi":"30000500","label":"order-124"}')
check "msatoshi that is not whole satoshis is refused" "jqcheck '${out}' '.error.code == -32602'"

out=$(ark_lncreateinvoice '{"label":"order-125"}')
check "msatoshi is required" "jqcheck '${out}' '.error.code == -32602'"

reset
BARKD_MODE=refused
out=$(ark_lncreateinvoice '{"msatoshi":"30000000","label":"order-126"}')
check "refused invoice frees its label" \
  "jqcheck '${out}' '.error.code == 422' && grep -q 'DELETE FROM ark_ln_invoice WHERE id=5' '${SQL_LOG}'"
BARKD_MODE=ok

reset
FEATURE_LIGHTNING=true
out=$(ark_lncreateinvoice '{"msatoshi":"30000000","label":"order-127"}')
check "with CLN the expiry comes from the decoded invoice" \
  "jqcheck '${out}' '.expires_at == 1762400900 and .payment_hash == \"${HASH}\"' && ! grep -q \"GET /lightning/receives/${INV}\" '${BARKD_LOG}'"
FEATURE_LIGHTNING=false

out=$(ark_lngetinvoice order-123)
check "invoice lookup returns the row and barkd's receive state" \
  "jqcheck '${out}' '.status == \"paid\" and .movementId == 15 and .amount_received_msat == 29840000 and .fee_sat == 160 and .receive_state == \"awaiting-payment\" and .msatoshi == 30000000'"

out=$(ark_lngetinvoice nolabel)
check "unknown invoice label" "jqcheck '${out}' '.error.code == -32602'"

# --- movements and callbacks -------------------------------------------------

reset
ark_process_movement "${receive_movement}"
check "lightning receive marks the invoice paid with the net amount and fee" \
  "grep -q \"UPDATE ark_ln_invoice SET status='paid', movement_id=15, wallet_generation='', received_sat=29840, fee_sat=160 WHERE payment_hash='${HASH}' AND status <> 'paid'\" '${SQL_LOG}' && ! grep -q 'INSERT INTO ark_receive' '${SQL_LOG}'"

NOTIFY_FAIL=1
ark_do_callbacks
check "failed callback counts a failure and stays due" \
  "grep -q 'UPDATE ark_ln_invoice SET callback_failures=callback_failures+1 WHERE id=5' '${SQL_LOG}' && ! grep -q 'SET calledback=true, calledback_ts' '${SQL_LOG}'"
NOTIFY_FAIL=
ark_do_callbacks
ark_do_callbacks
check "receive callback is posted once more and then marked delivered" \
  "[ \"\$(grep -c '^http://app/cb?a=1|2 ' '${NOTIFY_LOG}')\" -eq 2 ] && grep -q '^http://app/cb?a=1|2 {\"id\":5,\"event\":\"ark_lnreceive\",\"label\":\"order|123\",\"bolt11\":\"${INV}\",\"payment_hash\":\"${HASH}\",\"eventMessage\":\"ZXZlbnQ=\",\"msatoshi\":30000000,\"amount_received_msat\":29840000,\"fee_sat\":160,\"movementId\":15}$' '${NOTIFY_LOG}' && grep -q 'UPDATE ark_ln_invoice SET calledback=true, calledback_ts=CURRENT_TIMESTAMP WHERE id=5' '${SQL_LOG}'"
check "invoices without a callback URL are marked delivered" \
  "grep -q \"UPDATE ark_ln_invoice SET calledback=true WHERE NOT calledback AND status = 'paid' AND (callback_url IS NULL OR callback_url = '')\" '${SQL_LOG}'"

reset
SEND_EVENT=ZXZlbnQ=
ark_process_movement "$(send_movement successful)"
ark_process_movement "$(send_movement successful)"
ark_do_callbacks
ark_do_callbacks
check "send movement publishes the stored eventMessage exactly once" \
  "[ \"\$(grep -c '^ark_lnpay ' '${MQTT_LOG}')\" -eq 1 ] && grep -q '^ark_lnpay {\"payment_hash\":\"${HASH}\",\"movementId\":14,\"status\":\"complete\",\"eventMessage\":\"ZXZlbnQ=\"}$' '${MQTT_LOG}'"

reset
ark_process_movement "$(send_movement successful)"
check "a publication failure leaves the send due for another callback pass" \
  "! MQTT_FAIL=1 ark_do_callbacks && [ ! -f '${STATE}/published' ]"
ark_do_callbacks
check "the send is marked published after a successful retry" \
  "[ -f '${STATE}/published' ] && [ \"\$(grep -c '^ark_lnpay ' '${MQTT_LOG}')\" -eq 2 ]"

reset
ark_process_movement "$(send_movement failed)"
check "failed send movement is recorded as failed" \
  "grep -q \"UPDATE ark_ln_send SET status='failed', movement_id=14\" '${SQL_LOG}'"

reset
ark_process_movement "$(send_movement pending)"
check "pending send movement is left alone" "! grep -q 'UPDATE ark_ln_send' '${SQL_LOG}'"

reset
PREPAID=1
ark_manage_missed
check "catch-up expires unpaid invoices past their expiry" \
  "grep -q \"UPDATE ark_ln_invoice SET status='expired' WHERE status='unpaid' AND expires_at IS NOT NULL AND expires_at < EXTRACT(EPOCH FROM NOW())\" '${SQL_LOG}'"
check "catch-up processes the send movement" \
  "grep -q \"UPDATE ark_ln_send SET status='complete', movement_id=14\" '${SQL_LOG}'"
PREPAID=

# A historical outgoing movement can name the invoice without proving a Lightning send.
arkoor_movement='{"id":21,"status":"successful","subsystem":{"name":"bark.arkoor","kind":"send"},"metadata":{},"offchain_fee_sat":0,"sent_to":[{"destination":{"type":"invoice","value":"'${INV}'"},"amount_sat":1000}]}'
(
  barkd_call() {
    rm -f "$(barkd_http_code_file)"
    printf '%s %s %s\n' "${1}" "${2}" "${3:-}" >> "${BARKD_LOG}"
    case "${2}" in
      /wallet/connected) echo '{"connected":true}'; return 0 ;;
      /lightning/pay) echo "{\"message\":\"Payment sent\",\"payment_hash\":\"${HASH}\"}"; return 0 ;;
      "/lightning/sends/${INV}") printf '{"payment_hash":"%s"}' "${HASH}"; return 0 ;;
      /lightning/sends/*) printf 404 > "$(barkd_http_code_file)"; echo '{"message":"not found"}'; return 2 ;;
      /history*) if grep -q '^POST /lightning/pay' "${BARKD_LOG}" || [ -n "${PREPAID}" ]; then echo "[${arkoor_movement}]"; else echo '[]'; fi; return 0 ;;
    esac
  }
  reset
  out=$(ark_lnpay "{\"bolt11\":\"${INV}\",\"expected_msatoshi\":1000000}")
  check "a transfer without a Lightning receipt leaves the payment pending" \
    "jqcheck '${out}' '.status == \"pending\" and .movementId == null' && ! grep -q \"SET status='complete'\" '${SQL_LOG}'"
  ark_process_movement "${arkoor_movement}"
  check "a generic transfer callback cannot settle a Lightning payment" \
    "! grep -q \"SET status='complete'\" '${SQL_LOG}'"
  reset
  PREPAID=1
  out=$(ark_lnpay "{\"bolt11\":\"${INV}\"}" 2>/dev/null)
  check "unknown wallet history prevents resubmitting the invoice" \
    "jqcheck '${out}' '.error.code == -32001' && ! grep -q '^POST /lightning/pay' '${BARKD_LOG}'"
  printf 'complete' > "${STATE}/send_status"
  rc=0
  out=$(ark_lnpay "{\"bolt11\":\"${INV}\"}" 2>/dev/null) || rc=$?
  check "a recorded complete payment is returned with exit 0 without resubmission" \
    "[ '${rc}' -eq 0 ] && jqcheck '${out}' '.status == \"complete\" and .already_paid and .payment_preimage == null' && ! grep -q '^POST /lightning/pay' '${BARKD_LOG}'"
  printf 'pending' > "${STATE}/send_status"
  rc=0
  out=$(ark_lnpay "{\"bolt11\":\"${INV}\"}" 2>/dev/null) || rc=$?
  check "a recorded pending payment is returned with exit 1 without resubmission" \
    "[ '${rc}' -ne 0 ] && jqcheck '${out}' '.status == \"pending\" and .already_paid and .payment_preimage == null' && ! grep -q '^POST /lightning/pay' '${BARKD_LOG}'"
  native=$(send_movement successful)
  arkoor_movement="${arkoor_movement},${native}"
  out=$(ark_lnpay "{\"bolt11\":\"${INV}\"}")
  check "a native receipt preserves proof and fees when history also has another transfer" \
    "jqcheck '${out}' '.status == \"complete\" and .payment_preimage == \"${PRE}\" and .amount_sent_msat == 1077000' && ! grep -q '^POST /lightning/pay' '${BARKD_LOG}'"
  exit ${fail}
) || fail=1
PREPAID=

# --- Scuttle 1.0.0 HTTP 500 wrapped refusal, canceled, SSRF, DB errors -------

(
  barkd_call() {
    rm -f "$(barkd_http_code_file)"
    printf '%s %s %s\n' "${1}" "${2}" "${3:-}" >> "${BARKD_LOG}"
    case "${2}" in
      /wallet/connected) echo '{"connected":true}'; return 0 ;;
      /lightning/pay)
        printf 500 > "$(barkd_http_code_file)"
        echo '{"message":"Failed to pay invoice: Insufficient money available. Needed 5000 sat, but only 1000 sat is available"}'
        return 2 ;;
      "/lightning/sends/${INV}") printf '{"payment_hash":"%s"}' "${HASH}"; return 0 ;;
      /history*) echo '[]'; return 0 ;;
    esac
  }
  reset
  SEND_EVENT=ZXZlbnQ=
  out=$(ark_lnpay "{\"bolt11\":\"${INV}\",\"expected_msatoshi\":1000000,\"eventMessage\":\"ZXZlbnQ=\"}")
  check "HTTP 500 wrapped insufficient funds is refused, marked failed, and publishes immediately" \
    "jqcheck '${out}' '.error.code == 500' && grep -q '^insufficientfunds ' '${MQTT_LOG}' &&
     grep -q \"UPDATE ark_ln_send SET status='failed'\" '${SQL_LOG}' && grep -q '^ark_lnpay ' '${MQTT_LOG}'"
  reset
  printf 'failed' > "${STATE}/send_status"
  MQTT_FAIL=1
  SEND_EVENT=ZXZlbnQ=
  rc=0
  out=$(ark_lnpay "{\"bolt11\":\"${INV}\",\"expected_msatoshi\":1000000}" 2>/dev/null) || rc=$?
  check "unpublished prior failed payment never returns already_paid HTTP 200" \
    "[ '${rc}' -ne 0 ] && jqcheck '${out}' '.error.code == -32002 and (.already_paid // false) == false'"
  exit ${fail}
) || fail=1

reset
out=$(ark_lncreateinvoice '{"msatoshi":"30000000","label":"ssrf-inv","callbackUrl":"http://proxy:8888/ark_send"}')
check "ark_lncreateinvoice rejects internal callbackUrl SSRF before SQL" \
  "jqcheck '${out}' '.error.code == -32602' && ! grep -q 'INSERT INTO ark_ln_invoice' '${SQL_LOG}'"

reset
out=$(ark_lncreateinvoice '{"msatoshi":"30000000","label":"no-exp-inv"}')
check "ark_lncreateinvoice sets default expires_at when FEATURE_LIGHTNING=false and expiry omitted" \
  "jqcheck '${out}' '.expires_at != null and .expires_at > 1700000000'"

reset
out=$(ark_lngetinvoice db-err)
check "ark_lngetinvoice surfaces database errors instead of invoice not found" \
  "jqcheck '${out}' '.error.code == -32002'"

reset
ark_process_movement '{"id":19,"status":"canceled","subsystem":{"name":"bark.lightning_receive","kind":"receive"},"metadata":{"payment_hash":"'${HASH}'"}}'
check "canceled lightning receive marks unpaid invoice expired" \
  "grep -Fq \"UPDATE ark_ln_invoice SET status='expired', movement_id=19\" '${SQL_LOG}'"

# --- ordinary Core Lightning payments ----------------------------------------

# ln_pay itself, with the stubs put back over what its file defines.
. ./call_lightningd.sh
ln_call_lightningd() {
  printf '%s\n' "$*" >> "${CLN_LOG}"
  echo "{\"type\":\"bolt11 invoice\",\"valid\":true,\"payment_hash\":\"${HASH}\",\"amount_msat\":${CLN_AMOUNT},\"description\":\"shape\",\"routes\":[]}"
}
ln_listpays() {
  echo '{"pays":[{"status":"complete","payment_hash":"cln"}]}'
}

ark_lnpay() { touch "${STATE}/ark_lnpay"; return 1; }

reset
FEATURE_ARK=true
out=$(ln_pay "{\"bolt11\":\"${INV}\",\"expected_msatoshi\":1000000}")
check "ordinary ln_pay retains the Core Lightning result" \
  "jqcheck '${out}' '.payment_hash == \"cln\"' && [ ! -f '${STATE}/ark_lnpay' ]"

exit ${fail}
