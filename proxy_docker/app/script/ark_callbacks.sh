#!/bin/sh

. ./trace.sh
. ./sql.sh
. ./notify.sh
. ./ark.sh

# Turns barkd movements into Cyphernode callbacks.
#
# ark_process_movement is idempotent: a received payment is recorded once per
# watch and a job is completed once. Callbacks are posted through the
# notifier and retried by ark_do_callbacks until they succeed.
#
# Movement ids are read in the wallet generation in ARK_GENERATION, set by
# the caller (see ark_wallet_generation).

# ark_job_bind <movement json>
# A board, offboard or refresh whose reply was lost (or whose movement was
# created later) has no movement id yet. Its movement is above the job's
# history floor: for an offboard, the one that spends exactly the job's VTXOs;
# for a refresh, the round movement whose inputs are a superset of the job's
# VTXOs; for a board, the board movement, since at most one board at a time is
# without a movement.
ark_job_bind() {
  local movement=${1}
  local sub_name sub_kind movement_id kind inputs txid outputs

  sub_name=$(printf '%s' "${movement}" | jq -r '.subsystem.name // empty')
  sub_kind=$(printf '%s' "${movement}" | jq -r '.subsystem.kind // empty')
  case "${sub_name}" in
    bark.board)
      kind=board
      txid=$(printf '%s' "${movement}" | jq -r '.metadata.chain_anchor? | strings | split(":")[0]')
      ;;
    bark.offboard)
      kind=offboard
      txid=$(printf '%s' "${movement}" | jq -r '.metadata.offboard_txid? | strings')
      ;;
    bark.round)
      [ "${sub_kind}" = "refresh" ] || return 0
      kind=refresh
      txid=$(printf '%s' "${movement}" | jq -r '.metadata.funding_txid? | strings')
      ;;
    *) return 0 ;;
  esac
  movement_id=$(printf '%s' "${movement}" | jq -er '.id | numbers | select(. >= 0 and floor == .)') || return 1
  inputs=$(printf '%s' "${movement}" | jq -c '[.input_vtxos[]? | ascii_downcase] | unique') || return 1
  outputs=$(printf '%s' "${movement}" | jq -c '.output_vtxos // []') || return 1

  sql_params "UPDATE ark_job SET movement_id=:'movement'::integer,
      txid=COALESCE(NULLIF(:'txid', ''), txid),
      vtxos=CASE WHEN kind = 'board' AND :'outputs' <> '[]' THEN :'outputs' ELSE vtxos END
    WHERE id = (SELECT id FROM ark_job
      WHERE kind=:'kind' AND status='pending' AND movement_id IS NULL
        AND wallet_generation=:'generation' AND history_floor < :'movement'::integer
        AND (kind = 'board'
          OR (kind = 'offboard' AND COALESCE(NULLIF(vtxos, ''), '[]')::jsonb = :'inputs'::jsonb)
          OR (kind = 'refresh' AND :'inputs'::jsonb @> COALESCE(NULLIF(vtxos, ''), '[]')::jsonb))
        AND NOT EXISTS (SELECT 1 FROM ark_job b WHERE b.wallet_generation=:'generation' AND b.movement_id=:'movement'::integer)
      ORDER BY id LIMIT 1);" \
    -v "movement=${movement_id}" -v "kind=${kind}" -v "generation=${ARK_GENERATION:-}" \
    -v "inputs=${inputs}" -v "txid=${txid}" -v "outputs=${outputs}" > /dev/null
}

# ark_process_movement <movement json>
ark_process_movement() {
  trace "Entering ark_process_movement()..."

  local movement=${1}
  local status movement_id received job_status job_error
  local address amount line vtxos sub_name txid payment_hash

  status=$(printf '%s' "${movement}" | jq -er '.status | strings') || return 1
  movement_id=$(printf '%s' "${movement}" | jq -er '.id | numbers | select(. >= 0 and floor == .)') || return 1
  trace "[ark_process_movement] movement ${movement_id} status ${status}"

  ark_job_bind "${movement}" || return 1

  # Lightning movements carry their payment hash in the metadata; a failed
  # or canceled send is a terminal outcome too.
  sub_name=$(printf '%s' "${movement}" | jq -r '.subsystem.name // empty')
  case "${sub_name}" in
    bark.lightning_send)
      case "${status}" in
        successful) ark_ln_send_finish "$(printf '%s' "${movement}" | jq -r '.metadata.payment_hash // empty')" complete "${movement_id}" || return 1 ;;
        failed|canceled) ark_ln_send_finish "$(printf '%s' "${movement}" | jq -r '.metadata.payment_hash // empty')" failed "${movement_id}" || return 1 ;;
      esac
      ark_movement_upsert "${movement}" || return 1
      return 0
      ;;
    bark.lightning_receive)
      case "${status}" in
        successful)
          ark_ln_receive_movement "${movement}" || return 1
          ;;
        failed|canceled)
          payment_hash=$(printf '%s' "${movement}" | jq -r '.metadata.payment_hash // empty')
          if [ -n "${payment_hash}" ]; then
            sql "UPDATE ark_ln_invoice SET status='expired', movement_id=${movement_id}, wallet_generation='${ARK_GENERATION:-}'" \
              " WHERE payment_hash='$(sql_quote "${payment_hash}")' AND status='unpaid'" > /dev/null || return 1
          fi
          ;;
      esac
      ark_movement_upsert "${movement}" || return 1
      return 0
      ;;
  esac

  case "${status}" in
    successful) job_status=successful; job_error= ;;
    failed) job_status=failed; job_error='Ark movement failed' ;;
    canceled) job_status=failed; job_error='Ark movement canceled' ;;
    *)
      ark_movement_upsert "${movement}" || return 1
      return 0
      ;;
  esac

  vtxos=$(printf '%s' "${movement}" | jq -c '.output_vtxos // []') || return 1
  txid=$(printf '%s' "${movement}" | jq -r '
    if .subsystem.name == "bark.board" then (.metadata.chain_anchor? | strings | split(":")[0])
    elif .subsystem.name == "bark.offboard" then (.metadata.offboard_txid? | strings)
    elif .subsystem.name == "bark.round" then (.metadata.funding_txid? | strings)
    else "" end')

  if [ "${status}" = "successful" ]; then
    # Receives: one row per (movement, watch). A wallet recreated from its
    # seed records again what it still holds, under new movement ids, so a
    # payment whose VTXOs were all already recorded for the watch is skipped,
    # while a movement carrying any new VTXO is still recorded.
    received=$(printf '%s' "${movement}" | jq -c '.received_on[]? | select(.destination.type == "ark")') || return 1
    local IFS="
"
    for line in ${received}; do
      address=$(printf '%s' "${line}" | jq -er '.destination.value | strings') || return 1
      amount=$(printf '%s' "${line}" | jq -er '.amount_sat | numbers | select(. >= 0 and floor == .)') || return 1
      sql_params "INSERT INTO ark_receive (movement_id, ark_watching_id, address, amount_sat, vtxos, wallet_generation)
        SELECT :'movement'::integer, w.id, :'address', :'amount'::bigint, :'vtxos', :'generation'
        FROM ark_watching w WHERE w.watching AND LOWER(w.address)=LOWER(:'address')
          AND NOT (
            jsonb_array_length(:'vtxos'::jsonb) > 0
            AND NOT EXISTS (
              SELECT 1 FROM jsonb_array_elements_text(:'vtxos'::jsonb) v(vid)
              WHERE NOT EXISTS (
                SELECT 1 FROM ark_receive r
                WHERE r.ark_watching_id = w.id
                  AND COALESCE(NULLIF(r.vtxos, ''), '[]')::jsonb ? v.vid
              )
            )
          )
        ON CONFLICT (wallet_generation, movement_id, ark_watching_id) DO NOTHING;" \
        -v "movement=${movement_id}" -v "address=${address}" -v "amount=${amount}" -v "vtxos=${vtxos}" \
        -v "generation=${ARK_GENERATION:-}" > /dev/null || return 1
    done
    unset IFS
  fi

  # Jobs are bound to their movement by the reply or by ark_job_bind.
  # Backfill txid and (for non-offboard successful jobs) output VTXOs.
  sql_params "UPDATE ark_job SET status=:'job_status',
      error=CASE WHEN :'job_status' = 'successful' THEN NULL ELSE :'job_error' END,
      txid=COALESCE(NULLIF(:'txid', ''), txid),
      vtxos=CASE WHEN :'job_status' = 'successful' AND kind <> 'offboard' AND :'vtxos' <> '[]' THEN :'vtxos' ELSE vtxos END
    WHERE status='pending' AND movement_id=:'movement'::integer AND wallet_generation=:'generation';" \
    -v "job_status=${job_status}" -v "job_error=${job_error}" \
    -v "txid=${txid}" -v "vtxos=${vtxos}" -v "movement=${movement_id}" -v "generation=${ARK_GENERATION:-}" > /dev/null || return 1

  # Upsert after side effects so a final row in ark_movement serves as crash-safe
  # proof that receive/job state has already been recorded.
  ark_movement_upsert "${movement}" || return 1

  return 0
}

# ark_ln_receive_movement <movement json>
# The invoice amount is in received_on; what the wallet keeps after the
# server's fee is the effective balance.
ark_ln_receive_movement() {
  trace "Entering ark_ln_receive_movement()..."

  local movement_id payment_hash received fee

  movement_id=$(printf '%s' "${1}" | jq -r '.id')
  payment_hash=$(printf '%s' "${1}" | jq -r '.metadata.payment_hash // empty')
  received=$(printf '%s' "${1}" | jq -r '.effective_balance_sat // 0')
  fee=$(printf '%s' "${1}" | jq -r '.offchain_fee_sat // 0')
  [ -n "${payment_hash}" ] || return 0

  sql "UPDATE ark_ln_invoice SET status='paid', movement_id=${movement_id}, wallet_generation='${ARK_GENERATION:-}',"\
" received_sat=${received}, fee_sat=${fee}"\
" WHERE payment_hash='$(sql_quote "${payment_hash}")' AND status <> 'paid'" > /dev/null
}

# ark_drain_callbacks <mode> <handler> <select_base> <id_col> <fail_col>
# Drains all fresh (callback_failures = 0) rows first in bounded batches so dead
# webhooks never starve live deliveries. In full mode, also retries a small
# bounded budget of previously failed rows, skipping any row just attempted in
# the fresh pass.
ark_drain_callbacks() {
  local mode=${1} handler=${2} select_base=${3} id_col=${4} fail_col=${5}
  local rows row row_id count round last_id=0 seen_ids=" " failed=0
  local IFS="
"

  round=0
  while [ "${round}" -lt "${max_rounds}" ]; do
    round=$((round + 1))
    rows=$(sql_json "${select_base} AND COALESCE(${fail_col}, 0) = 0 AND ${id_col} > ${last_id} ORDER BY ${id_col} ASC LIMIT ${batch_limit}") || return 2
    [ -n "${rows}" ] || break
    count=0
    for row in ${rows}; do
      row_id=$(printf '%s' "${row}" | jq -r '.id // empty')
      [ -n "${row_id}" ] && seen_ids="${seen_ids}${row_id} " && last_id=${row_id}
      count=$((count + 1))
      "${handler}" "${row}" || failed=1
    done
    [ "${count}" -lt "${batch_limit}" ] && break
  done

  if [ "${mode}" != "fresh" ]; then
    local retry_clause=" AND COALESCE(${fail_col}, 0) > 0"
    [ "${max_failures}" -gt 0 ] && retry_clause="${retry_clause} AND COALESCE(${fail_col}, 0) < ${max_failures}"
    rows=$(sql_json "${select_base}${retry_clause} ORDER BY COALESCE(${fail_col}, 0) ASC, ${id_col} ASC LIMIT ${retry_limit}") || return 2
    for row in ${rows}; do
      row_id=$(printf '%s' "${row}" | jq -r '.id // empty')
      case "${seen_ids}" in *" ${row_id} "*) continue ;; esac
      "${handler}" "${row}" || failed=1
    done
  fi

  return "${failed}"
}

# Posts pending MQTT events and HTTP callbacks. The lock keeps the callback
# worker and proxycron from posting the same callback twice. MQTT publishing
# runs first so slow or dead HTTP webhooks never starve broker events. Fresh
# callbacks (callback_failures = 0) are always drained ahead of retries, and
# retries run under a small per-pass budget and failure cap so dead endpoints
# never head-of-line block live deliveries.
#
# Usage: ark_do_callbacks [full|fresh] (default: full)
ark_do_callbacks() {
  trace "Entering ark_do_callbacks(${1:-full})..."
  (
  local mode=${1:-full}
  local failed=0 rc=0
  local max_failures=${ARK_MAX_CALLBACK_FAILURES:-20}
  local batch_limit=${ARK_CALLBACK_BATCH:-25}
  local retry_limit=${ARK_CALLBACK_RETRY_BATCH:-5}
  local max_rounds=${ARK_CALLBACK_FRESH_ROUNDS:-10}

  if ! flock --timeout 60 8; then
    trace "[ark_do_callbacks] could not get the lock"
    exit 1
  fi

  case "${max_failures}" in ''|*[!0-9]*) max_failures=20 ;; esac
  case "${batch_limit}" in ''|*[!0-9]*|0) batch_limit=25 ;; esac
  case "${retry_limit}" in ''|*[!0-9]*|0) retry_limit=5 ;; esac
  case "${max_rounds}" in ''|*[!0-9]*|0) max_rounds=10 ;; esac

  # Publish MQTT events and mark callback-less rows before slow HTTP webhooks.
  ark_ln_publish_pending || failed=1
  sql "UPDATE ark_receive r SET calledback=true FROM ark_watching w WHERE w.id = r.ark_watching_id AND NOT r.calledback AND (w.callback_url IS NULL OR w.callback_url = '')" > /dev/null || failed=1
  sql "UPDATE ark_job SET calledback=true WHERE NOT calledback AND status <> 'pending' AND (callback_url IS NULL OR callback_url = '')" > /dev/null || failed=1
  sql "UPDATE ark_ln_invoice SET calledback=true WHERE NOT calledback AND status = 'paid' AND (callback_url IS NULL OR callback_url = '')" > /dev/null || failed=1

  ark_drain_callbacks "${mode}" ark_receive_callback \
    "SELECT r.id, w.callback_url, w.label, w.event_message, r.address, r.amount_sat, r.movement_id, r.vtxos, w.expected_amount_sat FROM ark_receive r JOIN ark_watching w ON w.id = r.ark_watching_id WHERE NOT r.calledback AND w.callback_url IS NOT NULL AND w.callback_url <> ''" \
    "r.id" "r.callback_failures"
  rc=$?; [ "${rc}" -eq 2 ] && exit 1; [ "${rc}" -ne 0 ] && failed=1

  ark_drain_callbacks "${mode}" ark_job_callback \
    "SELECT id, kind, label, callback_url, txid, movement_id, vtxos, status, error FROM ark_job WHERE NOT calledback AND status <> 'pending' AND callback_url IS NOT NULL AND callback_url <> ''" \
    "id" "callback_failures"
  rc=$?; [ "${rc}" -eq 2 ] && exit 1; [ "${rc}" -ne 0 ] && failed=1

  ark_drain_callbacks "${mode}" ark_ln_invoice_callback \
    "SELECT id, label, bolt11, payment_hash, callback_url, event_message, amount_sat, received_sat, fee_sat, movement_id FROM ark_ln_invoice WHERE NOT calledback AND status = 'paid' AND callback_url IS NOT NULL AND callback_url <> ''" \
    "id" "callback_failures"
  rc=$?; [ "${rc}" -eq 2 ] && exit 1; [ "${rc}" -ne 0 ] && failed=1

  exit "${failed}"
  ) 8>"${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}/ark-callbacks.lock"
}

# ark_receive_callback <json row>
ark_receive_callback() {
  trace "Entering ark_receive_callback()..."

  local row=${1}
  local id url data returncode

  id=$(printf '%s' "${row}" | jq -r '.id')
  url=$(printf '%s' "${row}" | jq -r '.callback_url')
  data=$(printf '%s' "${row}" | jq -c '
    {id: .id, event: "ark_receive", address: .address, "label": .label, eventMessage: .event_message,
     amount_sat: .amount_sat, expectedAmount: .expected_amount_sat, movementId: .movement_id,
     vtxos: (.vtxos | fromjson? // [])}')
  trace "[ark_receive_callback] data=${data}"

  notify_web "${url}" "${data}" "${TOR_ADDR_WATCH_WEBHOOKS}" > /dev/null
  returncode=$?
  trace_rc ${returncode}
  if [ "${returncode}" -eq 0 ]; then
    sql "UPDATE ark_receive SET calledback=true, calledback_ts=CURRENT_TIMESTAMP WHERE id=${id}" > /dev/null || return 1
  else
    trace "[ark_receive_callback] callback failed: ${url}"
    sql "UPDATE ark_receive SET callback_failures=callback_failures+1 WHERE id=${id}" > /dev/null || return 1
  fi
  return ${returncode}
}

# ark_job_callback <json row>
ark_job_callback() {
  trace "Entering ark_job_callback()..."

  local row=${1}
  local id url data returncode

  id=$(printf '%s' "${row}" | jq -r '.id')
  url=$(printf '%s' "${row}" | jq -r '.callback_url')
  data=$(printf '%s' "${row}" | jq -c '
    {id: .id, event: ("ark_" + .kind), "label": .label, status: .status, txid: .txid,
     movementId: .movement_id, vtxos: (.vtxos | fromjson? // []), error: .error}')
  trace "[ark_job_callback] data=${data}"

  notify_web "${url}" "${data}" "${TOR_TXID_WATCH_WEBHOOKS}" > /dev/null
  returncode=$?
  trace_rc ${returncode}
  if [ "${returncode}" -eq 0 ]; then
    sql "UPDATE ark_job SET calledback=true, calledback_ts=CURRENT_TIMESTAMP WHERE id=${id}" > /dev/null || return 1
  else
    trace "[ark_job_callback] callback failed: ${url}"
    sql "UPDATE ark_job SET callback_failures=callback_failures+1 WHERE id=${id}" > /dev/null || return 1
  fi
  return ${returncode}
}

# ark_ln_invoice_callback <json row>
ark_ln_invoice_callback() {
  trace "Entering ark_ln_invoice_callback()..."

  local row=${1}
  local id url data returncode

  id=$(printf '%s' "${row}" | jq -r '.id')
  url=$(printf '%s' "${row}" | jq -r '.callback_url')
  data=$(printf '%s' "${row}" | jq -c '
    {id: .id, event: "ark_lnreceive", "label": .label, bolt11: .bolt11, payment_hash: .payment_hash,
     eventMessage: .event_message, msatoshi: (.amount_sat * 1000),
     amount_received_msat: (if .received_sat then .received_sat * 1000 else null end),
     fee_sat: .fee_sat, movementId: .movement_id}')
  trace "[ark_ln_invoice_callback] data=${data}"

  notify_web "${url}" "${data}" "${TOR_ADDR_WATCH_WEBHOOKS}" > /dev/null
  returncode=$?
  trace_rc ${returncode}
  if [ "${returncode}" -eq 0 ]; then
    sql "UPDATE ark_ln_invoice SET calledback=true, calledback_ts=CURRENT_TIMESTAMP WHERE id=${id}" > /dev/null || return 1
  else
    trace "[ark_ln_invoice_callback] callback failed: ${url}"
    sql "UPDATE ark_ln_invoice SET callback_failures=callback_failures+1 WHERE id=${id}" > /dev/null || return 1
  fi
  return ${returncode}
}
