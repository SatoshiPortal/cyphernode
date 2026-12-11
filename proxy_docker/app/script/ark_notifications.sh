#!/bin/sh

. ./trace.sh
. ./sql.sh
. ./ark_callbacks.sh

# Long-polls barkd's notification stream and turns successful movements into
# callbacks. The cursor is kept in cyphernode_props so a restart resumes where
# it stopped. barkd keeps ten minutes of notifications; anything older is
# picked up by ark_manage_missed from proxycron.

ark_cursor_get() {
  sql "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_last_pushed_at'"
}

ark_cursor_set() {
  # Guard cursor updates with the catch-up lock and check wallet generation
  # so a stale notification poll cannot overwrite a fresh generation reset.
  (
    flock --timeout 30 7 || exit 1
    local db_gen
    db_gen=$(sql "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_wallet_generation'") || exit 1
    [ "${db_gen}" = "${ARK_GENERATION}" ] || exit 1
    sql_params "INSERT INTO cyphernode_props (category, property, value) VALUES ('ark', 'ark_last_pushed_at', :'cursor')
      ON CONFLICT (category, property) DO UPDATE SET value=EXCLUDED.value;" -v "cursor=${1}" > /dev/null
  ) 7>"${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}/ark-manage-missed.lock"
}

ark_wait_notifications() {
  trace "Entering ark_wait_notifications()..."

  local since=${1}
  local path response returncode notifications notification kind movement last_pushed_at generation db_gen

  path="/notifications/wait"
  [ -n "${since}" ] && path="${path}?since=$(printf '%s' "${since}" | jq -sRr @uri)"

  ARK_GENERATION=$(ark_wallet_generation) || return 1
  response=$(BARKD_TIMEOUT=120 barkd_call GET "${path}")
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    trace "[ark_wait_notifications] wait failed with ${returncode}"
    return 1
  fi
  date +%s > "${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}/ark-stream-healthy" 2>/dev/null || true
  # A wallet created during the wait starts a new generation; the catch-up
  # resets the cursors for it before any of its movements are processed.
  generation=$(ark_wallet_generation) || return 1
  db_gen=$(sql "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_wallet_generation'") || return 1
  if [ "${generation}" != "${ARK_GENERATION}" ] || [ "${db_gen}" != "${ARK_GENERATION}" ]; then
    trace "[ark_wait_notifications] wallet generation changed, running catch-up"
    ark_manage_missed async
    return 1
  fi

  notifications=$(printf '%s' "${response}" | jq -c '.notifications[]') || return 1
  local IFS="
"
  for notification in ${notifications}; do
    kind=$(printf '%s' "${notification}" | jq -r '.type')
    case "${kind}" in
      movement-created|movement-updated)
        movement=$(printf '%s' "${notification}" | jq -c '.movement')
        ark_process_movement "${movement}" || return 1
        ;;
      channel-lagging)
        trace "[ark_wait_notifications] stream lagged, running catch-up"
        ark_manage_missed async || return 1
        ;;
    esac
  done
  unset IFS

  last_pushed_at=$(printf '%s' "${response}" | jq -r '.last_pushed_at // empty') || return 1
  if [ -n "${last_pushed_at}" ] && [ "${last_pushed_at}" != "${since}" ]; then
    ark_cursor_set "${last_pushed_at}" || return 1
  fi

  if [ -n "${notifications}" ]; then
    # Signal the persistent callback worker instead of delivering HTTP webhooks
    # synchronously; slow or dead webhooks must never stall /notifications/wait
    # or trigger the stream's 10s error backoff.
    touch "${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}/ark-callbacks-dirty" 2>/dev/null || true
  fi

  return 0
}

# Persistent callback delivery loop decoupled from the barkd notification stream.
# Drains fresh callbacks immediately whenever new movements arrive, and runs a
# bounded retry pass every ARK_CALLBACK_RETRY_INTERVAL_SECS seconds.
ark_callback_loop() {
  local lock_dir=${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}
  local dirty_file="${lock_dir}/ark-callbacks-dirty"
  local retry_interval=${ARK_CALLBACK_RETRY_INTERVAL_SECS:-30}
  local last_retry=0 now mode

  case "${retry_interval}" in ''|*[!0-9]*|0) retry_interval=30 ;; esac

  while :; do
    now=$(date +%s)
    mode=
    if [ $((now - last_retry)) -ge "${retry_interval}" ]; then
      mode=full
      last_retry=${now}
    elif [ -e "${dirty_file}" ]; then
      mode=fresh
    fi
    if [ -n "${mode}" ]; then
      rm -f "${dirty_file}" 2>/dev/null || true
      ark_do_callbacks "${mode}" || trace "[ark_callback_loop] callback delivery (${mode}) remains pending"
      [ -e "${dirty_file}" ] && continue
    fi
    sleep 1
  done
}

. ./ark_manage_missed.sh

ark_callback_loop &
cb_pid=$!
trap 'kill "${cb_pid}" 2>/dev/null || true' EXIT TERM INT

# On start, catch up first so a long outage is covered before resuming the stream.
# Use async mode so HTTP webhook backlogs never delay starting /notifications/wait.
while ! ark_manage_missed async; do
  sleep 10
done

while :
do
  if ! since=$(ark_cursor_get); then
    sleep 10
    continue
  fi
  trace "[ark_notifications] since=${since}"
  if ark_wait_notifications "${since}"; then
    sleep 1
  else
    # barkd not ready or unreachable
    sleep 10
  fi
done
