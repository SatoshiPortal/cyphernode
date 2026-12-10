#!/bin/sh

. ./trace.sh
. ./sql.sh
. ./ark_callbacks.sh

# Runs from proxycron. Re-reads barkd's history so nothing is lost when the
# proxy was down or the notification stream lagged, then posts pending
# callbacks.
#
# The history floor is the highest movement id below which every movement is
# final. Above the floor, a movement is processed once when it is first seen
# final: either its id is above the highest id seen so far, or it was still
# pending at the previous run. A movement that stays pending therefore holds
# the floor without making every later run replay the movements after it.
#
# One run at a time: proxycron, the notification stream and the request
# handler can all start it, and a run can outlast the cron interval.

# ark_generation_sync <generation>
# A new wallet database numbers its movements from 1 again, so the history
# cursors start over when the wallet generation changes.
ark_generation_sync() {
  sql_params "WITH changed AS (
      UPDATE cyphernode_props SET value=:'generation'
      WHERE category='ark' AND property='ark_wallet_generation' AND value IS DISTINCT FROM :'generation'
      RETURNING 1)
    UPDATE cyphernode_props SET value=CASE property WHEN 'ark_history_pending' THEN '[]' WHEN 'ark_last_pushed_at' THEN '' ELSE '0' END
    WHERE category='ark' AND property IN ('ark_history_floor', 'ark_history_seen', 'ark_history_pending', 'ark_last_pushed_at')
      AND EXISTS (SELECT 1 FROM changed);" -v "generation=${1}" > /dev/null
}

# ark_jobs_resolve <history json>
# Binds boards and offboards whose reply was lost to their movement, and
# fails the ones that cannot have made one. barkd's calls end within the
# server's request timeout, so after ARK_JOB_RESOLVE_SECS a board without a
# board movement above its floor never boarded. An offboard can still be
# retried by barkd while it holds its VTXOs, so it fails only once none of
# them is locked.
ark_jobs_resolve() {
  local history=${1}
  local secs=${ARK_JOB_RESOLVE_SECS:-3600}
  local floor movements movement stale stale_refresh vtxos rounds locked held
  local unresolved="status='pending' AND movement_id IS NULL AND history_floor IS NOT NULL AND wallet_generation='${ARK_GENERATION}'"
  local old="inserted_ts < CURRENT_TIMESTAMP - INTERVAL '${secs} seconds'"

  case "${secs}" in ''|*[!0-9]*) return 1 ;; esac
  floor=$(sql "SELECT COALESCE(MIN(history_floor), -1) FROM ark_job WHERE ${unresolved}") || return 1
  [ "${floor}" != "-1" ] || return 0

  movements=$(printf '%s' "${history}" | jq -c --argjson f "${floor}" '
    [.[] | select(.id > $f and (
      .subsystem.name == "bark.board"
      or .subsystem.name == "bark.offboard"
      or (.subsystem.name == "bark.round" and .subsystem.kind == "refresh")
    ))] | sort_by(.id) | .[]') || return 1
  local IFS="
"
  for movement in ${movements}; do
    ark_job_bind "${movement}" || return 1
  done
  unset IFS

  sql "UPDATE ark_job SET status='failed', error='No board movement appeared in the wallet history; nothing was boarded'"\
" WHERE kind='board' AND ${unresolved} AND ${old}" > /dev/null || return 1

  stale=$(sql "SELECT COUNT(*) FROM ark_job WHERE kind='offboard' AND ${unresolved} AND ${old}") || return 1
  stale_refresh=$(sql "SELECT COUNT(*) FROM ark_job WHERE kind='refresh' AND ${unresolved} AND ${old}") || return 1
  [ "${stale}" != "0" ] || [ "${stale_refresh}" != "0" ] || return 0
  vtxos=$(ark_barkd_read /wallet/vtxos) || return 0
  locked=$(printf '%s' "${vtxos}" | jq -ce '[.[] | select(.state.type == "locked") | .id | ascii_downcase]') || return 0

  if [ "${stale}" != "0" ]; then
    sql_params "UPDATE ark_job SET status='failed', error='No offboard movement spends these VTXOs and none is locked; nothing was offboarded'
      WHERE kind='offboard' AND ${unresolved} AND ${old}
        AND NOT COALESCE(NULLIF(vtxos, ''), '[]')::jsonb ?| ARRAY(SELECT jsonb_array_elements_text(:'locked'::jsonb));" \
      -v "locked=${locked}" > /dev/null || return 1
  fi

  if [ "${stale_refresh}" != "0" ]; then
    rounds=$(ark_barkd_read /wallet/rounds) || return 0
    held=$(printf '%s\n%s\n' "${locked}" "${rounds}" | jq -cen '
      input as $locked | input as $rounds
      | ($locked + [$rounds[] | select((.status.type? // "") != "failed" and (.status.type? // "") != "canceled") | .participation.inputs[]? | ascii_downcase])
      | unique') || return 0
    sql_params "UPDATE ark_job SET status='failed', error='No refresh movement spends these VTXOs and none is locked or scheduled; nothing was refreshed'
      WHERE kind='refresh' AND ${unresolved} AND ${old}
        AND NOT COALESCE(NULLIF(vtxos, ''), '[]')::jsonb ?| ARRAY(SELECT jsonb_array_elements_text(:'held'::jsonb));" \
      -v "held=${held}" > /dev/null || return 1
  fi
}

ark_manage_missed() {
  trace "Entering ark_manage_missed(${1:-full})..."
  (
  local mode=${1:-full}
  local history floor seen pending new_floor new_seen new_pending movements movement jobs generation cached_final
  local lock_dir now stream_ts sync_ts stale_secs interval_secs unresolved_old

  lock_dir=${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}
  if ! flock --nonblock 7; then
    trace "[ark_manage_missed] could not get the lock"
    exit 1
  fi

  # Unpaid Lightning invoices past their expiry get no callback.
  sql "UPDATE ark_ln_invoice SET status='expired' WHERE status='unpaid' AND expires_at IS NOT NULL AND expires_at < EXTRACT(EPOCH FROM NOW())" > /dev/null || exit 1

  ARK_GENERATION=$(ark_wallet_generation) || exit 1

  # Periodic proxycron calls always deliver pending callbacks, but skip the
  # full barkd /history scan while ark_notifications.sh is healthy, no old
  # unresolved jobs wait for reconciliation, and the safety interval hasn't elapsed.
  if [ "${mode}" = "periodic" ]; then
    now=$(date +%s)
    stale_secs=${ARK_STREAM_STALE_SECS:-180}
    interval_secs=${ARK_MISSED_INTERVAL_SECS:-1800}
    stream_ts=$(cat "${lock_dir}/ark-stream-healthy" 2>/dev/null || echo 0)
    sync_ts=$(cat "${lock_dir}/ark-history-synced" 2>/dev/null || echo 0)
    case "${stream_ts}" in ''|*[!0-9]*) stream_ts=0 ;; esac
    case "${sync_ts}" in ''|*[!0-9]*) sync_ts=0 ;; esac
    if [ $((now - stream_ts)) -le "${stale_secs}" ] && [ $((now - sync_ts)) -lt "${interval_secs}" ]; then
      unresolved_old=$(sql "SELECT COUNT(*) FROM ark_job
        WHERE status='pending' AND movement_id IS NULL AND history_floor IS NOT NULL
          AND wallet_generation='${ARK_GENERATION}'
          AND inserted_ts < CURRENT_TIMESTAMP - INTERVAL '60 seconds'") || unresolved_old=1
      if [ "${unresolved_old}" = "0" ]; then
        trace "[ark_manage_missed] periodic: stream healthy, skipping full /history scan"
        ark_do_callbacks || trace "[ark_manage_missed] callback delivery remains pending"
        exit 0
      fi
    fi
  fi

  if ! history=$(ark_barkd_read /history); then
    trace "[ark_manage_missed] barkd history unavailable"
    ark_do_callbacks
    exit 1
  fi
  printf '%s' "${history}" | jq -e 'type == "array"' > /dev/null || exit 1
  # The history must come from the wallet the generation names.
  generation=$(ark_wallet_generation) || exit 1
  [ "${generation}" = "${ARK_GENERATION}" ] || exit 1
  ark_generation_sync "${ARK_GENERATION}" || exit 1

  floor=$(sql "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_history_floor'") || exit 1
  floor=${floor:-0}
  seen=$(sql "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_history_seen'") || exit 1
  seen=${seen:-${floor}}
  pending=$(sql "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_history_pending'") || exit 1
  pending=${pending:-[]}

  # Pure Ark receives already recorded in ark_receive and pure outgoing arkoor
  # sends (which have no watch/job/LN side effects) only need bulk caching below;
  # skipping them avoids thousands of redundant shell/psql forks on restart.
  cached_final=$(sql_params "SELECT COALESCE(json_agg(DISTINCT movement_id), '[]') FROM ark_receive
    WHERE wallet_generation=:'generation' AND movement_id > :'floor'::integer;" \
    -v "generation=${ARK_GENERATION}" -v "floor=${floor}") || cached_final='[]'
  case "${cached_final}" in '['*']') ;; *) cached_final='[]' ;; esac

  movements=$(printf '%s' "${history}" | jq -c --argjson f "${floor}" --argjson s "${seen}" --argjson p "${pending}" --argjson c "${cached_final}" '
    ($c | map({(tostring): true}) | add // {}) as $rec_done
    | .[] | select((.status == "successful" or .status == "failed" or .status == "canceled") and .id > $f)
    | select(.id > $s or (.id as $i | $p | any(.[]; . == $i)))
    | select((.subsystem.name? == "bark.arkoor" and .subsystem.kind? == "send" and ([.received_on[]? | select(.destination.type == "ark")] | length) == 0) | not)
    | select((
        (.subsystem.name? == "bark.arkoor" or .subsystem.name? == "" or .subsystem.name? == null)
        and ([.received_on[]? | select(.destination.type == "ark")] | length) > 0
        and $rec_done[.id | tostring] == true
      ) | not)') || exit 1
  local IFS="
"
  for movement in ${movements}; do
    ark_process_movement "${movement}" || exit 1
  done
  unset IFS

  # Bulk-cache after replaying missed movements so ark_movement never masks an
  # unprocessed movement if a previous run crashed mid-replay.
  printf '%s' "${history}" | ark_movements_cache_bulk "${ARK_GENERATION}" || exit 1

  ark_jobs_resolve "${history}" || exit 1

  # A movement may have become final before the job was bound to it.
  # Reconcile those pending jobs even when their movement is below the floor.
  jobs=$(sql "SELECT COALESCE(json_agg(DISTINCT movement_id), '[]') FROM ark_job WHERE status='pending' AND movement_id IS NOT NULL"\
" AND wallet_generation='${ARK_GENERATION}'") || exit 1
  if [ "${jobs}" != '[]' ]; then
    movements=$(printf '%s' "${history}" | jq -c --argjson jobs "${jobs}" '
      .[] | select(.status == "successful" or .status == "failed" or .status == "canceled")
      | select(.id as $i | $jobs | any(.[]; . == $i))') || exit 1
    local IFS="
"
    for movement in ${movements}; do
      ark_process_movement "${movement}" || exit 1
    done
    unset IFS
  fi

  new_floor=$(printf '%s' "${history}" | jq --argjson f "${floor}" '
    ([.[] | select(.status == "pending") | .id] | min) as $p
    | (if $p then $p - 1 else ([.[].id] | max // 0) end) | if . > $f then . else $f end') || exit 1
  new_seen=$(printf '%s' "${history}" | jq --argjson s "${seen}" '[.[].id] | max // 0 | if . > $s then . else $s end') || exit 1
  new_pending=$(printf '%s' "${history}" | jq -c '[.[] | select(.status == "pending") | .id]') || exit 1
  if [ "${new_floor}" != "${floor}" ] || [ "${new_seen}" != "${seen}" ] || [ "${new_pending}" != "${pending}" ]; then
    sql_params "INSERT INTO cyphernode_props (category, property, value) VALUES
      ('ark', 'ark_history_floor', :'floor'), ('ark', 'ark_history_seen', :'seen'),
      ('ark', 'ark_history_pending', :'pending') ON CONFLICT (category, property) DO UPDATE SET value=EXCLUDED.value;" \
      -v "floor=${new_floor}" -v "seen=${new_seen}" -v "pending=${new_pending}" > /dev/null || exit 1
  fi

  date +%s > "${lock_dir}/ark-history-synced" 2>/dev/null || true
  if [ "${mode}" = "async" ]; then
    touch "${lock_dir}/ark-callbacks-dirty" 2>/dev/null || true
  else
    ark_do_callbacks || trace "[ark_manage_missed] callback delivery remains pending"
  fi
  exit 0
  ) 7>"${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}/ark-manage-missed.lock"
}
