#!/bin/sh

. ./trace.sh
. ./sql.sh
. ./sendtobarkd.sh

# Ark wallet operations through barkd. Amounts are in satoshis.

sql_quote() {
  printf '%s' "${1}" | sed "s/'/''/g"
}

# Runs a SELECT and prints one JSON object per row, so values containing the
# psql field separator survive.
sql_json() {
  sql "SELECT row_to_json(t) FROM (${1}) t"
}

# Read the statement from stdin so psql can quote Ark SQL literal variables.
sql_params() {
  local statement=${1}
  shift
  printf '%s\n' "${statement}" | psql -qAtX -v ON_ERROR_STOP=1 -h postgres -U cyphernode "$@"
}

# Streams SQL/COPY commands from stdin to PostgreSQL (avoids ARG_MAX on large payloads).
sql_stdin() {
  psql -qAtX -v ON_ERROR_STOP=1 -h postgres -U cyphernode
}

# A locked wallet database is a transient read failure under concurrent
# barkd requests. Reads have no payment side effect and can be retried.
ark_barkd_read() {
  local path=${1} response returncode message attempt=0
  while :; do
    response=$(barkd_call GET "${path}")
    returncode=$?
    [ "${returncode}" -eq 0 ] && { printf '%s' "${response}"; return 0; }
    message=$(printf '%s' "${response}" | jq -r '.message // .error // empty' 2>/dev/null)
    if [ "${returncode}" -ne 2 ] || [ "${attempt}" -ge 3 ] ||
       ! printf '%s' "${message}" | grep -qi 'database is locked'; then
      printf '%s' "${response}"
      return "${returncode}"
    fi
    attempt=$((attempt + 1))
    sleep 0.2
  done
}

ark_database_locked() {
  printf '%s' "${1}" | jq -r '.message // .error // empty' 2>/dev/null |
    grep -qi 'database is locked'
}

# barkd's entrypoint gives each wallet database it creates a new generation
# and publishes it next to the bearer token. Movement ids start over in a new
# database, so a stored movement id is only compared within its generation.
# A wallet created before generations existed has the empty generation.
ark_wallet_generation() {
  local file=${BARKD_GENERATION_FILE:-${BARKD_TOKEN_FILE%/*}/wallet_generation}
  local generation
  [ -e "${file}" ] || return 0
  generation=$(cat "${file}") || return 1
  case "${generation}" in *[!0-9a-f]*) return 1 ;; esac
  printf '%s' "${generation}"
}

# Cache a single barkd movement JSON object in PostgreSQL so hot-path lookups
# (ark_getmovement, ark_getinfo, ark_history_top) never scan barkd /history.
ark_movement_upsert() {
  local movement=${1} gen=${2:-${ARK_GENERATION:-}}
  local mid status sub_name sub_kind completed_at
  mid=$(printf '%s' "${movement}" | jq -er '.id | numbers | select(. >= 0 and floor == .)') || return 1
  status=$(printf '%s' "${movement}" | jq -er '.status | strings') || return 1
  sub_name=$(printf '%s' "${movement}" | jq -r '.subsystem.name // empty')
  sub_kind=$(printf '%s' "${movement}" | jq -r '.subsystem.kind // empty')
  completed_at=$(printf '%s' "${movement}" | jq -r '.time.completed_at // empty')

  sql_params "INSERT INTO ark_movement (wallet_generation, movement_id, status, subsystem_name, subsystem_kind, completed_at, payload)
    VALUES (:'generation', :'movement'::integer, :'status', :'sub_name', :'sub_kind', NULLIF(:'completed_at', ''), :'payload'::jsonb)
    ON CONFLICT (wallet_generation, movement_id) DO UPDATE SET
      status=EXCLUDED.status,
      subsystem_name=EXCLUDED.subsystem_name,
      subsystem_kind=EXCLUDED.subsystem_kind,
      completed_at=EXCLUDED.completed_at,
      payload=EXCLUDED.payload,
      updated_ts=CURRENT_TIMESTAMP
    WHERE ark_movement.status IS DISTINCT FROM EXCLUDED.status
       OR ark_movement.payload IS DISTINCT FROM EXCLUDED.payload;" \
    -v "generation=${gen}" -v "movement=${mid}" -v "status=${status}" \
    -v "sub_name=${sub_name}" -v "sub_kind=${sub_kind}" -v "completed_at=${completed_at}" \
    -v "payload=${movement}" > /dev/null
}

# Bulk-caches a barkd /history JSON array read from stdin via COPY (no ARG_MAX).
ark_movements_cache_bulk() {
  local gen=${1:-${ARK_GENERATION:-}}
  local gen_q
  gen_q=$(sql_quote "${gen}")
  {
    printf 'CREATE TEMP TABLE _ark_m (j jsonb);\nCOPY _ark_m (j) FROM STDIN;\n'
    jq -c '.[]' | sed 's/\\/\\\\/g'
    printf '\\.\n'
    cat <<SQL
INSERT INTO ark_movement (wallet_generation, movement_id, status, subsystem_name, subsystem_kind, completed_at, payload)
SELECT '${gen_q}',
       (j->>'id')::integer,
       COALESCE(j->>'status', ''),
       COALESCE(j->'subsystem'->>'name', ''),
       COALESCE(j->'subsystem'->>'kind', ''),
       j->'time'->>'completed_at',
       j
FROM _ark_m
WHERE (j->>'id') ~ '^[0-9]+$'
ON CONFLICT (wallet_generation, movement_id) DO UPDATE SET
  status = EXCLUDED.status,
  subsystem_name = EXCLUDED.subsystem_name,
  subsystem_kind = EXCLUDED.subsystem_kind,
  completed_at = EXCLUDED.completed_at,
  payload = EXCLUDED.payload,
  updated_ts = CURRENT_TIMESTAMP
WHERE ark_movement.status IS DISTINCT FROM EXCLUDED.status
   OR ark_movement.payload IS DISTINCT FROM EXCLUDED.payload;
SQL
  } | sql_stdin > /dev/null
}

# The highest movement id in the wallet history, 0 when it is empty.
ark_history_top() {
  local gen cached history
  gen=$(ark_wallet_generation 2>/dev/null || true)
  cached=$(sql_params "SELECT GREATEST(
    COALESCE((SELECT MAX(movement_id) FROM ark_movement WHERE wallet_generation=:'generation'), 0),
    COALESCE((SELECT MAX(movement_id) FROM ark_job WHERE wallet_generation=:'generation'), 0),
    CASE WHEN COALESCE((SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_wallet_generation'), '') = :'generation'
      THEN COALESCE(NULLIF((SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_history_seen'), '')::integer, 0)
      ELSE 0 END
  );" -v "generation=${gen}" 2>/dev/null)
  case "${cached}" in
    ''|*[!0-9]*) ;;
    *)
      if [ "${cached}" -gt 0 ]; then
        printf '%s' "${cached}"
        return 0
      fi
      ;;
  esac
  history=$(ark_barkd_read /history) || return 1
  printf '%s' "${history}" | jq -er 'if type == "array" then [.[].id] | max // 0 else empty end'
}

ARK_ADDRESS_PATTERN='\A((ark|tark)1[ac-hj-np-z02-9]{20,}|(ARK|TARK)1[AC-HJ-NP-Z02-9]{20,})\z'

ark_is_address() {
  jq -en --arg address "${1}" --arg pattern "${ARK_ADDRESS_PATTERN}" '$address | test($pattern)' > /dev/null
}

ark_request_address() {
  printf '%s' "${1}" | jq -er --arg pattern "${ARK_ADDRESS_PATTERN}" '.address | strings | select(test($pattern)) | ascii_downcase'
}

# ark_is_valid_callback_url <url>
# Rejects non-HTTP(S) schemes, whitespace/quotes/control chars, leading '-',
# and internal Cyphernode container hosts (preventing watcher-to-spender SSRF).
ark_is_valid_callback_url() {
  local url=${1} host
  [ -n "${url}" ] || return 1
  jq -en --arg u "${url}" '
    $u | test("\\Ahttps?://[^\\s\"'\''\\\\<>\\x00-\\x1f\\x7f]+\\z")
    and (startswith("-") | not)' > /dev/null || return 1
  [ "${ARK_ALLOW_INTERNAL_CALLBACKS:-false}" = "true" ] && return 0
  host=$(printf '%s' "${url}" | jq -Rr '
    sub("^https?://"; "")
    | split("/")[0] | split("?")[0] | split("#")[0]
    | sub("^[^@]*@"; "")
    | if startswith("[") then (split("]")[0] | ltrimstr("[")) else split(":")[0] end
    | ascii_downcase')
  [ -n "${host}" ] || return 1
  case "${host}" in
    proxy|barkd|bitcoin|bitcoind|elements|elementsd|lightning|lightningd|paymentalist|gatekeeper|broker|postgres|notifier|otsclient|tor|localhost|0.0.0.0|::1|127.*)
      return 1 ;;
  esac
  return 0
}

# ark_validate_address_payload <address> <network> <server_pubkey>
# Validates a Bark Bech32m Ark address (VERSION_POLICY = 1, network HRP,
# 4-byte ArkId = SHA256(server_pubkey)[0..4], Pubkey VTXO policy, and
# delivery entries matching bark::Wallet::validate_arkoor_address).
ark_validate_address_payload() {
  local raw=${1} network=${2} pubkey=${3}
  local addr hrp expected_hrp data len payload_len
  local chk=1 v b i c acc=0 bits=0 byte
  local expected_ark_id actual_ark_id=''
  local byte_count=0 bytes=''
  local nonzero k deliv_count=0 has_mailbox=0 dlen dtype d0 d1

  ark_is_address "${raw}" || return 1
  case "${network}" in
    bitcoin|mainnet) expected_hrp=ark ;;
    testnet|testnet4|signet|regtest|mutinynet) expected_hrp=tark ;;
    *) return 1 ;;
  esac
  case "${pubkey}" in
    02*|03*) [ "${#pubkey}" -eq 66 ] || return 1 ;;
    *) return 1 ;;
  esac
  case "${pubkey}" in *[!0-9a-fA-F]*) return 1 ;; esac
  expected_ark_id=$(printf '%s' "${pubkey}" | xxd -r -p | sha256sum | cut -c1-8)

  addr=$(printf '%s' "${raw}" | tr 'A-Z' 'a-z')
  hrp=${addr%%1*}
  data=${addr#*1}
  [ "${hrp}" = "${expected_hrp}" ] || return 1
  len=${#data}
  [ "${len}" -ge 8 ] || return 1

  if [ "${hrp}" = "ark" ]; then
    set -- 3 3 3 0 1 18 11
  else
    set -- 3 3 3 3 0 20 1 18 11
  fi
  for v in "$@"; do
    b=$((chk >> 25))
    chk=$((((chk & 0x1ffffff) << 5) ^ v))
    [ $((b & 1)) -ne 0 ] && chk=$((chk ^ 0x3b6a57b2))
    [ $((b & 2)) -ne 0 ] && chk=$((chk ^ 0x26508e6d))
    [ $((b & 4)) -ne 0 ] && chk=$((chk ^ 0x1ea119fa))
    [ $((b & 8)) -ne 0 ] && chk=$((chk ^ 0x3d4233dd))
    [ $((b & 16)) -ne 0 ] && chk=$((chk ^ 0x2a1462b3))
  done

  payload_len=$((len - 6))
  i=0
  while [ -n "${data}" ]; do
    c=${data%${data#?}}
    data=${data#?}
    case "${c}" in
      q) v=0 ;;  p) v=1 ;;  z) v=2 ;;  r) v=3 ;;  y) v=4 ;;  9) v=5 ;;  x) v=6 ;;  8) v=7 ;;
      g) v=8 ;;  f) v=9 ;;  2) v=10 ;; t) v=11 ;; v) v=12 ;; d) v=13 ;; w) v=14 ;; 0) v=15 ;;
      s) v=16 ;; 3) v=17 ;; j) v=18 ;; n) v=19 ;; 5) v=20 ;; 4) v=21 ;; k) v=22 ;; h) v=23 ;;
      c) v=24 ;; e) v=25 ;; 6) v=26 ;; m) v=27 ;; u) v=28 ;; a) v=29 ;; 7) v=30 ;; l) v=31 ;;
      *) return 1 ;;
    esac

    b=$((chk >> 25))
    chk=$((((chk & 0x1ffffff) << 5) ^ v))
    [ $((b & 1)) -ne 0 ] && chk=$((chk ^ 0x3b6a57b2))
    [ $((b & 2)) -ne 0 ] && chk=$((chk ^ 0x26508e6d))
    [ $((b & 4)) -ne 0 ] && chk=$((chk ^ 0x1ea119fa))
    [ $((b & 8)) -ne 0 ] && chk=$((chk ^ 0x3d4233dd))
    [ $((b & 16)) -ne 0 ] && chk=$((chk ^ 0x2a1462b3))

    if [ "${i}" -eq 0 ]; then
      # VERSION_POLICY (Fe32::P = 1); rejects Arkade v0 (q = 0) and unknown versions.
      [ "${v}" -eq 1 ] || return 1
    elif [ "${i}" -lt "${payload_len}" ]; then
      acc=$(((acc << 5) | v))
      bits=$((bits + 5))
      while [ "${bits}" -ge 8 ]; do
        bits=$((bits - 8))
        byte=$(((acc >> bits) & 255))
        if [ "${byte_count}" -lt 4 ]; then
          actual_ark_id="${actual_ark_id}$(printf '%02x' "${byte}")"
        else
          bytes="${bytes} ${byte}"
        fi
        byte_count=$((byte_count + 1))
      done
    fi
    i=$((i + 1))
  done

  # Bech32m constant 0x2bc830a3 = 734539939
  [ "${chk}" -eq 734539939 ] || return 1
  [ "${bits}" -lt 5 ] || return 1
  [ $((acc & ((1 << bits) - 1))) -eq 0 ] || return 1
  [ "${byte_count}" -ge 5 ] || return 1
  [ "${actual_ark_id}" = "${expected_ark_id}" ] || return 1

  # Policy: CompactSize(34), VTXO_POLICY_PUBKEY(0x00), compressed pubkey (0x02|0x03 + 32B non-zero).
  set -- ${bytes}
  [ "$#" -ge 35 ] || return 1
  [ "$1" -eq 34 ] || return 1
  [ "$2" -eq 0 ] || return 1
  [ "$3" -eq 2 ] || [ "$3" -eq 3 ] || return 1
  shift 3
  nonzero=0; k=0
  while [ "${k}" -lt 32 ]; do
    [ "$1" -ne 0 ] && nonzero=1
    shift
    k=$((k + 1))
  done
  [ "${nonzero}" -eq 1 ] || return 1

  # Deliveries: zero or more CompactSize-prefixed entries to exact EOF.
  # Empty is allowed; non-empty must include at least one valid ServerMailbox (0x01).
  while [ "$#" -gt 0 ]; do
    deliv_count=$((deliv_count + 1))
    dlen=$1; shift
    if [ "${dlen}" -eq 253 ]; then
      [ "$#" -ge 2 ] || return 1
      d0=$1; d1=$2; shift 2
      dlen=$((d0 | (d1 << 8)))
    elif [ "${dlen}" -gt 253 ]; then
      return 1
    fi
    [ "${dlen}" -ge 1 ] && [ "$#" -ge "${dlen}" ] || return 1
    dtype=$1; shift
    dlen=$((dlen - 1))
    if [ "${dtype}" -eq 1 ]; then
      [ "${dlen}" -eq 33 ] || return 1
      [ "$1" -eq 2 ] || [ "$1" -eq 3 ] || return 1
      shift
      nonzero=0; k=0
      while [ "${k}" -lt 32 ]; do
        [ "$1" -ne 0 ] && nonzero=1
        shift
        k=$((k + 1))
      done
      [ "${nonzero}" -eq 1 ] || return 1
      has_mailbox=1
    else
      shift "${dlen}"
    fi
  done

  if [ "${deliv_count}" -gt 0 ] && [ "${has_mailbox}" -eq 0 ]; then
    return 1
  fi
  return 0
}

# ark_validateaddress: {"address":"ark1..."} or bare address string
ark_validateaddress() {
  trace "Entering ark_validateaddress()..."

  local input=${1} address info returncode network pubkey
  case "${input}" in
    '{'*)
      address=$(printf '%s' "${input}" | jq -r 'if (.address | type) == "string" then .address else "" end' 2>/dev/null)
      ;;
    *)
      address=${input}
      ;;
  esac

  info=$(ark_barkd_read /wallet/ark-info)
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    barkd_error "${returncode}" "${info}"
    return 1
  fi
  network=$(printf '%s' "${info}" | jq -r '.network // empty' 2>/dev/null)
  pubkey=$(printf '%s' "${info}" | jq -r '.server_pubkey // empty' 2>/dev/null)
  if [ -z "${network}" ] || [ -z "${pubkey}" ]; then
    echo '{"error":{"code":-32001,"message":"Ark server info unavailable"}}'
    return 1
  fi

  if [ -n "${address}" ] && ark_validate_address_payload "${address}" "${network}" "${pubkey}"; then
    jq -cn --arg a "$(printf '%s' "${address}" | tr 'A-Z' 'a-z')" --arg n "${network}" \
      '{isvalid: true, address: $a, network: $n}'
  else
    echo '{"isvalid":false}'
  fi
  return 0
}

ark_is_insufficient_funds() {
  printf '%s' "${1}" | jq -r '.message // .error // empty' 2>/dev/null |
    grep -qi 'insufficient money available'
}

ark_getinfo() {
  trace "Entering ark_getinfo()..."

  local connected info next_round balance vtxos gen last_refresh returncode

  connected=$(ark_barkd_read /wallet/connected)
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    barkd_error "${returncode}" "${connected}"
    return 1
  fi
  info=$(ark_barkd_read /wallet/ark-info) || info='null'
  next_round=$(ark_barkd_read /wallet/next-round) || next_round='null'
  balance=$(ark_barkd_read /wallet/balance) || balance='null'
  vtxos=$(ark_barkd_read /wallet/vtxos) || vtxos='[]'
  gen=$(ark_wallet_generation 2>/dev/null || true)
  last_refresh=$(sql_params "SELECT json_build_object('movementId', movement_id, 'completed_at', completed_at)::text
    FROM ark_movement
    WHERE wallet_generation=:'generation' AND subsystem_kind='refresh' AND status='successful'
    ORDER BY movement_id DESC LIMIT 1;" -v "generation=${gen}" 2>/dev/null)
  [ -n "${last_refresh}" ] || last_refresh='null'

  # Health: money that is not spendable shows in balance, coins that need
  # merging in vtxos, and a wallet whose refresh keeps failing in
  # last_refresh. The coin list is too big for arguments.
  printf '%s\n' "${vtxos}" | jq -cn --argjson connected "${connected}" --argjson info "${info}" \
    --argjson next_round "${next_round}" --argjson balance "${balance}" --argjson last_refresh "${last_refresh}" '
    input as $vtxos
    | ([$vtxos[] | select(.state.type == "spendable")]) as $spendable
    | {connected: $connected.connected, ark_info: $info, next_round: $next_round,
       balance: $balance,
       vtxos: {count: ($vtxos | length), spendable: ($spendable | length),
               soonest_expiry_height: ([$spendable[].expiry_height] | min)},
       last_refresh: $last_refresh}'
}

# Simple passthroughs
ark_barkd_get() {
  trace "Entering ark_barkd_get(${1})..."

  local response returncode
  response=$(ark_barkd_read "${1}")
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    barkd_error "${returncode}" "${response}"
    return 1
  fi
  printf '%s' "${response}"
}

ark_barkd_post() {
  trace "Entering ark_barkd_post(${1})..."

  local response returncode attempt=0
  while :; do
    response=$(barkd_call POST "${1}" "${2}")
    returncode=$?
    if [ "${3:-}" != retry_address ] || [ "${returncode}" -ne 2 ] ||
       [ "${attempt}" -ge 3 ] || ! ark_database_locked "${response}"; then
      break
    fi
    # The first address may have been allocated, but no money was sent.
    attempt=$((attempt + 1))
    sleep 0.2
  done
  if [ "${returncode}" -ne 0 ]; then
    barkd_error "${returncode}" "${response}"
    return 1
  fi
  printf '%s' "${response}"
}

ark_getbalance() {
  ark_barkd_get /wallet/balance
}

ark_listvtxos() {
  ark_barkd_get /wallet/vtxos
}

# Returns 0 when the PostgreSQL ark_movement cache has completed initial sync,
# the notification stream heartbeat is fresh, and the cached generation matches.
ark_cache_is_fresh() {
  local gen=${1:-}
  local lock_dir=${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}
  local stale_secs=${ARK_STREAM_STALE_SECS:-180}
  local now stream_ts db_gen

  [ -e "${lock_dir}/ark-history-synced" ] || return 1
  [ -e "${lock_dir}/ark-stream-healthy" ] || return 1
  stream_ts=$(cat "${lock_dir}/ark-stream-healthy" 2>/dev/null || echo 0)
  case "${stream_ts}" in ''|*[!0-9]*) return 1 ;; esac
  case "${stale_secs}" in ''|*[!0-9]*|0) stale_secs=180 ;; esac
  now=$(date +%s)
  [ $((now - stream_ts)) -le "${stale_secs}" ] || return 1
  db_gen=$(sql "SELECT value FROM cyphernode_props WHERE category='ark' AND property='ark_wallet_generation'" 2>/dev/null) || return 1
  [ "${db_gen}" = "${gen}" ]
}

# ark_listmovements [filter_json]
# Without a filter (GET /ark_listmovements), proxies barkd /history unchanged.
# With a filter JSON object (POST /ark_listmovements), serves narrow queries
# (limit, status, after_id, input_vtxos/include_pending) from the Postgres
# ark_movement cache when fresh, and serves address queries directly from
# barkd /history?type=ark&value=<address> for authoritative reconciliation.
ark_listmovements() {
  local request=${1:-}
  local address after_id limit status has_vtxos include_pending gen history out gen_q cond

  if [ -z "${request}" ] || [ "${request}" = "{}" ]; then
    ark_barkd_get /history
    return $?
  fi

  if ! printf '%s' "${request}" | jq -e 'type == "object"' > /dev/null 2>&1; then
    echo '{"error":{"code":-32602,"message":"filter must be a JSON object"}}'
    return 1
  fi

  address=$(printf '%s' "${request}" | jq -r 'if .address == null then "" elif (.address | type) == "string" then .address else "__INVALID__" end')
  if [ "${address}" = "__INVALID__" ] || { [ -n "${address}" ] && ! ark_is_address "${address}"; }; then
    echo '{"error":{"code":-5,"message":"Invalid Ark address"}}'
    return 1
  fi
  [ -n "${address}" ] && address=$(printf '%s' "${address}" | tr 'A-Z' 'a-z')

  after_id=$(printf '%s' "${request}" | jq -r 'if .after_id == null then "" elif (.after_id | type) == "number" and .after_id >= 0 and (.after_id | floor) == .after_id then (.after_id | tostring) else "__INVALID__" end')
  if [ "${after_id}" = "__INVALID__" ]; then
    echo '{"error":{"code":-32602,"message":"after_id must be a non-negative integer"}}'
    return 1
  fi

  limit=$(printf '%s' "${request}" | jq -r 'if .limit == null then "" elif (.limit | type) == "number" and .limit >= 1 and .limit <= 10000 and (.limit | floor) == .limit then (.limit | tostring) else "__INVALID__" end')
  if [ "${limit}" = "__INVALID__" ]; then
    echo '{"error":{"code":-32602,"message":"limit must be an integer between 1 and 10000"}}'
    return 1
  fi

  status=$(printf '%s' "${request}" | jq -r 'if .status == null then "" elif (.status | type) == "string" then .status else "__INVALID__" end')
  case "${status}" in
    ''|pending|successful|failed|canceled) ;;
    *)
      echo '{"error":{"code":-32602,"message":"status must be pending, successful, failed, or canceled"}}'
      return 1
      ;;
  esac

  has_vtxos=$(printf '%s' "${request}" | jq -r 'if has("input_vtxos") and .input_vtxos != null then "true" else "false" end')
  if [ "${has_vtxos}" = "true" ]; then
    if ! printf '%s' "${request}" | jq -e '(.input_vtxos | type) == "array" and all(.input_vtxos[]; type == "string" and test("^[A-Za-z0-9:._-]+$"))' > /dev/null 2>&1; then
      echo '{"error":{"code":-32602,"message":"input_vtxos must be an array of valid VTXO ids"}}'
      return 1
    fi
  fi
  include_pending=$(printf '%s' "${request}" | jq -r 'if .include_pending == true then "true" else "false" end')

  # Address queries hit barkd directly so payout crash recovery is always authoritative.
  if [ -n "${address}" ]; then
    history=$(ark_barkd_get "/history?type=ark&value=${address}") || { printf '%s' "${history}"; return 1; }
    printf '%s\n%s\n' "${request}" "${history}" | jq -cn '
      input as $req | input as $hist
      | [ $hist[]
          | select(($req.after_id == null) or (.id > $req.after_id))
          | select(($req.status == null) or (.status == $req.status)) ]
      | if $req.limit != null then (sort_by(.id) | reverse | .[:$req.limit]) else . end'
    return $?
  fi

  gen=$(ark_wallet_generation 2>/dev/null || true)
  if ark_cache_is_fresh "${gen}"; then
    if [ "${has_vtxos}" = "true" ]; then
      gen_q=$(sql_quote "${gen}")
      if [ "${include_pending}" = "true" ]; then
        cond="(status = 'pending' OR (status = 'successful' AND (payload->'input_vtxos') ?| ARRAY(SELECT vid FROM _v)))"
      else
        cond="(status IN ('pending','successful') AND (payload->'input_vtxos') ?| ARRAY(SELECT vid FROM _v))"
      fi
      out=$({
        printf 'CREATE TEMP TABLE _v (vid text);\nCOPY _v (vid) FROM STDIN;\n'
        printf '%s' "${request}" | jq -r '.input_vtxos[]'
        printf '\\.\n'
        cat <<SQL
SELECT COALESCE(json_agg(payload ORDER BY movement_id ASC), '[]'::json)
FROM ark_movement
WHERE wallet_generation = '${gen_q}'
  AND ${cond};
SQL
      } | sql_stdin 2>/dev/null)
    else
      local where="wallet_generation=:'generation'"
      [ -n "${status}" ] && where="${where} AND status=:'status'"
      [ -n "${after_id}" ] && where="${where} AND movement_id > :'after_id'::integer"
      if [ -n "${limit}" ]; then
        out=$(sql_params "SELECT COALESCE(json_agg(payload ORDER BY movement_id DESC), '[]'::json)
          FROM (SELECT movement_id, payload FROM ark_movement WHERE ${where} ORDER BY movement_id DESC LIMIT ${limit}) t;" \
          -v "generation=${gen}" -v "status=${status}" -v "after_id=${after_id:-0}" 2>/dev/null)
      else
        out=$(sql_params "SELECT COALESCE(json_agg(payload ORDER BY movement_id ASC), '[]'::json)
          FROM ark_movement WHERE ${where};" \
          -v "generation=${gen}" -v "status=${status}" -v "after_id=${after_id:-0}" 2>/dev/null)
      fi
    fi
    if [ -n "${out}" ]; then
      printf '%s' "${out}"
      return 0
    fi
  fi

  # Cache stale or unavailable: fall back to live barkd /history with identical filtering.
  history=$(ark_barkd_get /history) || { printf '%s' "${history}"; return 1; }
  printf '%s\n%s\n' "${request}" "${history}" | jq -cn '
    input as $req | input as $hist
    | (if ($req.input_vtxos? | type) == "array" then ($req.input_vtxos | map({(.): true}) | add // {}) else null end) as $vset
    | [ $hist[]
        | select(($req.after_id == null) or (.id > $req.after_id))
        | select(($req.status == null) or (.status == $req.status))
        | select($vset == null or
            ($req.include_pending == true and .status == "pending") or
            ((.status == "pending" or .status == "successful") and any(.input_vtxos[]?; $vset[.] == true))) ]
    | if $req.limit != null then (sort_by(.id) | reverse | .[:$req.limit]) else . end'
}

ark_getmovement() {
  trace "Entering ark_getmovement(${1})..."

  local id=${1}
  local gen history movement

  case "${id}" in
    ''|*[!0-9]*)
      echo '{"error":{"code":-32602,"message":"movement id must be an integer"}}'
      return 1
      ;;
  esac

  gen=$(ark_wallet_generation 2>/dev/null || true)
  movement=$(sql_params "SELECT payload::text FROM ark_movement WHERE wallet_generation=:'generation' AND movement_id=:'id'::integer;" \
    -v "generation=${gen}" -v "id=${id}" 2>/dev/null)
  if [ -n "${movement}" ]; then
    printf '%s' "${movement}"
    return 0
  fi

  history=$(ark_barkd_get /history) || { printf '%s' "${history}"; return 1; }
  movement=$(printf '%s' "${history}" | jq -c --argjson id "${id}" '.[] | select(.id == $id)')
  if [ -z "${movement}" ]; then
    echo '{"error":{"code":-32602,"message":"movement not found"}}'
    return 1
  fi
  ark_movement_upsert "${movement}" "${gen}" 2>/dev/null || true
  printf '%s' "${movement}"
}

ark_getnewaddress() {
  ark_barkd_post /wallet/addresses/next '' retry_address
}

ark_onchain_getnewaddress() {
  ark_barkd_post /onchain/addresses/next '' retry_address
}

ark_onchain_getbalance() {
  ark_barkd_get /onchain/balance
}

# ark_offboardfee: {"address":"bc1...","vtxos":["<vtxo_id>",...]}
ark_offboardfee() {
  trace "Entering ark_offboardfee()..."

  local request=${1} address vtxos body
  address=$(printf '%s' "${request}" | jq -r 'if (.address | type) == "string" then .address else empty end')
  if [ -z "${address}" ]; then
    echo '{"error":{"code":-32602,"message":"address is required"}}'
    return 1
  fi
  vtxos=$(printf '%s' "${request}" | jq -ce '.vtxos | select(type == "array" and length > 0 and all(.[]; type == "string")) | map(ascii_downcase) | unique') || {
    echo '{"error":{"code":-32602,"message":"vtxos must be a non-empty list"}}'
    return 1
  }
  body=$(jq -cn --arg a "${address}" --argjson v "${vtxos}" '{address: $a, vtxos: $v}')
  ark_barkd_post /fees/offboard "${body}" retry_address
}

# ark_send: {"destination":"ark1...","amount":12345,"eventMessage":"eyJ..."}
#
# Like spend: one call, one payment, the outcome in the reply. barkd does not
# return the movement it made, so the reply carries the one new successful
# movement to the destination for that amount, or null when there is none or
# more than one. Idempotency is the caller's, as with spend.
ark_send() {
  trace "Entering ark_send()..."

  local request=${1}
  local destination amount event_message
  local connected floor history response returncode message matched_movement movement_id

  destination=$(printf '%s' "${request}" | jq -r '.destination // empty')
  amount=$(printf '%s' "${request}" | jq -r '.amount // empty')
  event_message=$(printf '%s' "${request}" | jq -r '.eventMessage // empty')

  case "${amount}" in
    ''|*[!0-9]*|0*)
      echo '{"error":{"code":-32602,"message":"amount must be a positive integer number of satoshis"}}'
      return 1
      ;;
  esac
  if ! ark_is_address "${destination}"; then
    echo '{"error":{"code":-5,"message":"Invalid Ark address"}}'
    return 1
  fi
  destination=$(printf '%s' "${destination}" | tr 'A-Z' 'a-z')

  # barkd reports a lost server connection as an invalid address.
  connected=$(ark_barkd_read /wallet/connected)
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    barkd_error "${returncode}" "${connected}"
    return 1
  fi
  if [ "$(printf '%s' "${connected}" | jq -r '.connected')" != "true" ]; then
    echo '{"error":{"code":-32003,"message":"Ark server not connected; nothing was sent"}}'
    return 1
  fi

  history=$(ark_barkd_read "/history?type=ark&value=${destination}") || {
    echo '{"error":{"code":-32001,"message":"Ark payment history unavailable; nothing was sent"}}'
    return 1
  }
  floor=$(printf '%s' "${history}" | jq -er 'if type == "array" then [.[].id] | max // 0 else empty end') || {
    echo '{"error":{"code":-32001,"message":"Ark payment history invalid; nothing was sent"}}'
    return 1
  }
  response=$(barkd_call POST /wallet/send "$(jq -cn --arg d "${destination}" --argjson a "${amount}" '{destination: $d, amount_sat: $a}')")
  returncode=$?
  trace "[ark_send] response=${response}"
  if [ "${returncode}" -eq 1 ]; then
    # Transport failure: barkd may or may not have paid.
    echo '{"error":{"code":-32001,"message":"barkd unreachable, outcome unknown; check ark_listmovements"}}'
    return 1
  fi
  if [ "${returncode}" -ne 0 ]; then
    if ark_database_locked "${response}"; then
      # The action may exist before it appears in history. An empty history
      # result cannot prove that a second send is safe.
      echo '{"error":{"code":-32001,"message":"Ark payment outcome unknown after a wallet lock; check ark_listmovements"}}'
      return 1
    fi
    message=$(printf '%s' "${response}" | jq -r '.message // .error // empty' 2>/dev/null)
    if ark_is_insufficient_funds "${response}"; then
      trace "[ark_send] mosquitto_pub -h broker -t insufficientfunds"
      mosquitto_pub -h broker -t insufficientfunds -m "$(jq -cn --arg m "${message}" '{method: "ark_send", error: $m}')"
    fi
    barkd_error "${returncode}" "${response}"
    return 1
  fi

  message=$(printf '%s' "${response}" | jq -r '.message // ""')
  movement_id=
  if [ -n "${floor}" ]; then
    matched_movement=$(ark_find_send_movement "${destination}" "${amount}" "${floor}")
    if [ -n "${matched_movement}" ]; then
      movement_id=$(printf '%s' "${matched_movement}" | jq -r '.id // empty')
      ark_movement_upsert "${matched_movement}" "$(ark_wallet_generation 2>/dev/null || true)" 2>/dev/null || true
    fi
  fi

  if [ -n "${event_message}" ]; then
    trace "[ark_send] mosquitto_pub -h broker -t ark_send"
    mosquitto_pub -h broker -t ark_send -m "$(jq -cn --arg d "${destination}" --argjson a "${amount}" \
      --argjson m "${movement_id:-null}" --arg e "${event_message}" \
      '{destination: $d, amount_sat: $a, movementId: $m, eventMessage: $e}')"
  fi

  jq -cn --arg d "${destination}" --argjson a "${amount}" --argjson m "${movement_id:-null}" --arg message "${message}" \
    '{status: "accepted", movementId: $m, details: {destination: $d, amount_sat: $a, message: $message}}'
}

# ark_find_send_movement <destination> <amount> <floor>
# The one successful (or in-flight pending) movement after the floor that paid
# amount to the destination; nothing when there is none or more than one.
ark_find_send_movement() {
  ark_barkd_read "/history?type=ark&value=${1}" | jq -c --arg d "${1}" --argjson a "${2}" --argjson f "${3}" '
    [ .[] | select((.status == "successful" or .status == "pending") and .id > $f)
      | select(any(.sent_to[]; .destination.type == "ark" and (.destination.value | ascii_downcase) == $d and .amount_sat == $a)) ] as $matches
    | ([$matches[] | select(.status == "successful")]) as $ok
    | if ($ok | length) == 1 then $ok[0]
      elif ($ok | length) == 0 and ($matches | length) == 1 then $matches[0]
      else empty end'
}

# ark_find_refresh_movement <vtxos json array> <floor>
# Best-effort lookup of the delegated refresh movement created above floor
# whose input_vtxos is a superset of the requested vtxos.
ark_find_refresh_movement() {
  local gen cached found
  gen=$(ark_wallet_generation 2>/dev/null || true)
  cached=$(sql_params "SELECT COALESCE(json_agg(payload ORDER BY movement_id), '[]')::text
    FROM ark_movement
    WHERE wallet_generation=:'generation' AND movement_id > :'floor'::integer
      AND subsystem_name='bark.round' AND subsystem_kind='refresh';" \
    -v "generation=${gen}" -v "floor=${2}" 2>/dev/null)
  if [ -n "${cached}" ] && [ "${cached}" != '[]' ]; then
    found=$(printf '%s' "${cached}" | jq -r --argjson v "${1}" --argjson f "${2}" '
      [ .[] | select(.id > $f and .subsystem.name == "bark.round" and .subsystem.kind == "refresh")
        | ([.input_vtxos[]? | ascii_downcase]) as $in
        | select(all($v[]; . as $req | $in | index($req) != null)) ]
      | if length == 1 then .[0].id else empty end')
    if [ -n "${found}" ]; then
      printf '%s' "${found}"
      return 0
    fi
  fi
  ark_barkd_read /history | jq -r --argjson v "${1}" --argjson f "${2}" '
    [ .[] | select(.id > $f and .subsystem.name == "bark.round" and .subsystem.kind == "refresh")
      | ([.input_vtxos[]? | ascii_downcase]) as $in
      | select(all($v[]; . as $req | $in | index($req) != null)) ]
    | if length == 1 then .[0].id else empty end'
}

# ark_job_prepare <kind> <label>
# Sets generation and floor for a new job, the highest movement id before it
# is submitted. A job whose reply is lost is found later among the movements
# above its floor. Returns 2 when the label is already recorded.
ark_job_prepare() {
  local existing
  if [ -z "${2}" ]; then
    echo '{"error":{"code":-32602,"message":"label is required"}}'
    return 1
  fi
  existing=$(sql "SELECT id FROM ark_job WHERE label='$(sql_quote "${2}")'") || {
    echo '{"error":{"code":-32002,"message":"Could not read Ark jobs"}}'
    return 1
  }
  [ -z "${existing}" ] || return 2
  generation=$(ark_wallet_generation) || {
    echo '{"error":{"code":-32002,"message":"Ark wallet generation unreadable; nothing was sent"}}'
    return 1
  }
  floor=$(ark_history_top) || {
    echo '{"error":{"code":-32001,"message":"Ark payment history unavailable; nothing was sent"}}'
    return 1
  }
}

# ark_board_funding_address: {"lifetime_blocks":288} or {"expiry_height":12345} or {}
# Opens a board cosign session and returns {address, expiry_height, funding}.
ark_board_funding_address() {
  trace "Entering ark_board_funding_address()..."

  local request=${1:-"{}"}
  local lifetime expiry body response returncode

  if [ -z "${request}" ]; then
    request='{}'
  fi
  lifetime=$(printf '%s' "${request}" | jq -r '.lifetime_blocks // empty')
  expiry=$(printf '%s' "${request}" | jq -r '.expiry_height // empty')

  if [ -n "${lifetime}" ] && [ -n "${expiry}" ]; then
    echo '{"error":{"code":-32602,"message":"specify at most one of lifetime_blocks or expiry_height"}}'
    return 1
  fi
  if [ -n "${lifetime}" ]; then
    case "${lifetime}" in
      *[!0-9]*|0*)
        echo '{"error":{"code":-32602,"message":"lifetime_blocks must be a positive integer"}}'
        return 1
        ;;
    esac
    body=$(jq -cn --argjson l "${lifetime}" '{lifetime_blocks: $l}')
  elif [ -n "${expiry}" ]; then
    case "${expiry}" in
      *[!0-9]*|0*)
        echo '{"error":{"code":-32602,"message":"expiry_height must be a positive integer"}}'
        return 1
        ;;
    esac
    body=$(jq -cn --argjson e "${expiry}" '{expiry_height: $e}')
  else
    body='{}'
  fi

  response=$(barkd_call POST /boards/funding-address "${body}")
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    barkd_error "${returncode}" "${response}"
    return 1
  fi
  printf '%s\n' "${response}"
}

# ark_board: {"amount":100000,"label":"topup-1","callbackURL":"..."} or {"all":true,...}
#   or {"psbt":"cHNidP8...","funding":{...},"label":"decoy-board-1","callbackURL":"..."}
#
# The job is recorded before barkd is called so a repeated label cannot board
# twice. A refusal leaves the job failed with barkd's message. barkd takes
# no request id, so a board whose reply is lost is identified as the board
# movement above its floor: only one board at a time may be without a
# movement.
ark_board() {
  trace "Entering ark_board()..."

  local request=${1}
  local amount all psbt funding funding_type label callback_url generation floor
  local response returncode txid vtxos movement_id amount_sat id body

  amount=$(printf '%s' "${request}" | jq -r '.amount // empty')
  all=$(printf '%s' "${request}" | jq -r '.all // false')
  psbt=$(printf '%s' "${request}" | jq -r '.psbt // empty')
  funding=$(printf '%s' "${request}" | jq -c '.funding // empty')
  funding_type=$(printf '%s' "${request}" | jq -r '.funding | type')
  label=$(printf '%s' "${request}" | jq -r '.label // empty')
  callback_url=$(printf '%s' "${request}" | jq -r '.callbackURL // empty')
  if [ -n "${callback_url}" ] && ! ark_is_valid_callback_url "${callback_url}"; then
    echo '{"error":{"code":-32602,"message":"Invalid callbackURL"}}'
    return 1
  fi

  if [ -n "${psbt}" ]; then
    if [ "${all}" = "true" ] || [ -n "${amount}" ]; then
      echo '{"error":{"code":-32602,"message":"psbt cannot be combined with amount or all"}}'
      return 1
    fi
    if [ "${funding_type}" != "object" ]; then
      echo '{"error":{"code":-32602,"message":"funding session object is required with psbt"}}'
      return 1
    fi
  elif [ "${all}" != "true" ]; then
    case "${amount}" in
      ''|*[!0-9]*|0*)
        echo '{"error":{"code":-32602,"message":"amount must be a positive integer number of satoshis, or all must be true, or psbt must be set"}}'
        return 1
        ;;
    esac
  fi
  ark_job_prepare board "${label}"
  case $? in
    0) ;;
    2) ark_getjob "${label}" board; return $? ;;
    *) return 1 ;;
  esac
  id=$(ark_job_insert board "${label}" "${callback_url}" '[]' "${floor}" "${generation}")
  case $? in
    0) ;;
    2) ark_getjob "${label}" board; return $? ;;
    3) ark_job_busy "${generation}"; return 1 ;;
    *) printf '%s' "${id}"; return 1 ;;
  esac

  if [ -n "${psbt}" ]; then
    body=$(printf '%s' "${request}" | jq -c '{psbt: .psbt, funding: .funding}')
    response=$(barkd_call POST /boards/board-psbt "${body}")
    returncode=$?
  elif [ "${all}" = "true" ]; then
    response=$(barkd_call POST /boards/board-all)
    returncode=$?
  else
    response=$(barkd_call POST /boards/board-amount "$(jq -cn --argjson a "${amount}" '{amount_sat: $a}')")
    returncode=$?
  fi
  if [ "${returncode}" -ne 0 ]; then
    ark_job_fail "${id}" "${returncode}" "${response}" "${label}"
    return 1
  fi

  txid=$(printf '%s' "${response}" | jq -r '.funding_tx.txid // empty')
  vtxos=$(printf '%s' "${response}" | jq -c '.vtxos // []')
  movement_id=$(printf '%s' "${response}" | jq -r '.movement_id | numbers | select(. >= 0 and floor == .)')
  amount_sat=$(printf '%s' "${response}" | jq -r '.amount_sat | numbers | select(. >= 0 and floor == .)')
  if ! sql "UPDATE ark_job SET txid='$(sql_quote "${txid}")', vtxos='$(sql_quote "${vtxos}")', movement_id=COALESCE(${movement_id:-NULL}, movement_id) WHERE id=${id}" > /dev/null; then
    ark_job_unknown "${id}" "${label}"
    return 1
  fi

  jq -cn --argjson id "${id}" --arg lbl "${label}" --arg txid "${txid}" --argjson vtxos "${vtxos}" \
    --arg cb "${callback_url}" --argjson m "${movement_id:-null}" --argjson amt "${amount_sat:-null}" \
    '{id: $id, event: "ark_board", "label": $lbl, status: "pending", txid: $txid, movementId: $m, vtxos: $vtxos, amount_sat: $amt, callbackURL: (if $cb == "" then null else $cb end)}'
}

# ark_offboard: {"vtxos":["..."],"address":"bc1...","label":"exit-1","callbackURL":"..."} or {"all":true,...}
#
# The VTXOs an offboard spends identify it in the wallet history, so they are
# recorded with the job before barkd is called. Offboarding all is
# offboarding every spendable VTXO, named here for that reason.
ark_offboard() {
  trace "Entering ark_offboard()..."

  local request=${1}
  local vtxos all address label callback_url body generation floor
  local response returncode txid movement_id id

  all=$(printf '%s' "${request}" | jq -r '.all // false')
  address=$(printf '%s' "${request}" | jq -r '.address // empty')
  label=$(printf '%s' "${request}" | jq -r '.label // empty')
  callback_url=$(printf '%s' "${request}" | jq -r '.callbackURL // empty')
  if [ -n "${callback_url}" ] && ! ark_is_valid_callback_url "${callback_url}"; then
    echo '{"error":{"code":-32602,"message":"Invalid callbackURL"}}'
    return 1
  fi

  if [ "${all}" != "true" ]; then
    vtxos=$(printf '%s' "${request}" | jq -ce '.vtxos | select(type == "array" and length > 0 and all(.[]; type == "string")) | map(ascii_downcase) | unique') || {
      echo '{"error":{"code":-32602,"message":"vtxos must be a non-empty list, or all must be true"}}'
      return 1
    }
  fi
  ark_job_prepare offboard "${label}"
  case $? in
    0) ;;
    2) ark_getjob "${label}" offboard; return $? ;;
    *) return 1 ;;
  esac
  if [ "${all}" = "true" ]; then
    response=$(ark_barkd_read /wallet/vtxos) || {
      echo '{"error":{"code":-32001,"message":"Ark VTXOs unavailable; nothing was sent"}}'
      return 1
    }
    vtxos=$(printf '%s' "${response}" | jq -ce '[.[] | select(.state.type == "spendable") | .id | ascii_downcase] | unique') || {
      echo '{"error":{"code":-32001,"message":"Ark VTXOs invalid; nothing was sent"}}'
      return 1
    }
    if [ "${vtxos}" = '[]' ]; then
      echo '{"error":{"code":-32602,"message":"No spendable VTXOs to offboard"}}'
      return 1
    fi
  fi
  id=$(ark_job_insert offboard "${label}" "${callback_url}" "${vtxos}" "${floor}" "${generation}")
  case $? in
    0) ;;
    2) ark_getjob "${label}" offboard; return $? ;;
    *) printf '%s' "${id}"; return 1 ;;
  esac

  body=$(jq -cn --arg a "${address}" --argjson v "${vtxos}" '{address: (if $a == "" then null else $a end), vtxos: $v}')
  response=$(barkd_call POST /wallet/offboard/vtxos "${body}")
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    ark_job_fail "${id}" "${returncode}" "${response}" "${label}"
    return 1
  fi

  txid=$(printf '%s' "${response}" | jq -r '.offboard_txid // empty')
  movement_id=$(printf '%s' "${response}" | jq -r '.movement_id | numbers | select(. >= 0 and floor == .)')
  if ! sql "UPDATE ark_job SET txid='$(sql_quote "${txid}")', movement_id=COALESCE(${movement_id:-NULL}, movement_id) WHERE id=${id}" > /dev/null; then
    ark_job_unknown "${id}" "${label}"
    return 1
  fi

  jq -cn --argjson id "${id}" --arg lbl "${label}" --arg txid "${txid}" --argjson m "${movement_id:-null}" \
    --arg cb "${callback_url}" \
    '{id: $id, event: "ark_offboard", "label": $lbl, status: "pending", txid: $txid, movementId: $m, callbackURL: (if $cb == "" then null else $cb end)}'
}

# ark_refresh: {"vtxos":["..."],"label":"refresh-1","callbackURL":"...","height":N}
#
# Registers the specified VTXOs for a delegated refresh with barkd. Because
# barkd bundles every due-for-refresh VTXO into the round participation,
# matching in wallet history uses superset containment on input_vtxos.
ark_refresh() {
  trace "Entering ark_refresh()..."

  local request=${1}
  local vtxos label callback_url height body generation floor
  local response returncode txid movement_id id

  label=$(printf '%s' "${request}" | jq -r '.label // empty')
  callback_url=$(printf '%s' "${request}" | jq -r '.callbackURL // empty')
  height=$(printf '%s' "${request}" | jq -r '.height // empty')

  if [ -n "${callback_url}" ] && ! ark_is_valid_callback_url "${callback_url}"; then
    echo '{"error":{"code":-32602,"message":"Invalid callbackURL"}}'
    return 1
  fi
  if [ -n "${height}" ]; then
    case "${height}" in
      *[!0-9]*|0*)
        echo '{"error":{"code":-32602,"message":"height must be a positive integer"}}'
        return 1
        ;;
    esac
  fi
  vtxos=$(printf '%s' "${request}" | jq -ce '.vtxos | select(type == "array" and length > 0 and all(.[]; type == "string")) | map(ascii_downcase) | unique') || {
    echo '{"error":{"code":-32602,"message":"vtxos must be a non-empty list"}}'
    return 1
  }

  ark_job_prepare refresh "${label}"
  case $? in
    0) ;;
    2) ark_getjob "${label}" refresh; return $? ;;
    *) return 1 ;;
  esac

  id=$(ark_job_insert refresh "${label}" "${callback_url}" "${vtxos}" "${floor}" "${generation}")
  case $? in
    0) ;;
    2) ark_getjob "${label}" refresh; return $? ;;
    *) printf '%s' "${id}"; return 1 ;;
  esac

  body=$(jq -cn --argjson v "${vtxos}" --arg h "${height}" \
    '{vtxos: $v} + (if $h == "" then {} else {height: ($h | tonumber)} end)')
  response=$(barkd_call POST /wallet/refresh/delegated/vtxos "${body}")
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    ark_job_fail "${id}" "${returncode}" "${response}" "${label}"
    return 1
  fi

  txid=$(printf '%s' "${response}" | jq -r '.funding_txid // empty')
  movement_id=
  [ -z "${height}" ] && movement_id=$(ark_find_refresh_movement "${vtxos}" "${floor}")
  if ! sql "UPDATE ark_job SET txid=COALESCE(NULLIF('$(sql_quote "${txid}")', ''), txid), movement_id=COALESCE(${movement_id:-NULL}, movement_id) WHERE id=${id}" > /dev/null; then
    ark_job_unknown "${id}" "${label}"
    return 1
  fi

  jq -cn --argjson id "${id}" --arg lbl "${label}" --arg txid "${txid}" --argjson m "${movement_id:-null}" \
    --argjson vtxos "${vtxos}" --arg cb "${callback_url}" \
    '{id: $id, event: "ark_refresh", kind: "refresh", "label": $lbl, status: "pending",
      txid: (if $txid == "" then null else $txid end), movementId: $m, vtxos: $vtxos,
      callbackURL: (if $cb == "" then null else $cb end)}'
}

# ark_job_insert <kind> <label> <callback url> <vtxos json> <history floor> <generation>
# Prints the new job id. Returns 2 when the label is taken, 3 when another
# board is still without a movement, or 1 with an error document.
ark_job_insert() {
  local kind=${1}
  local label=${2}
  local callback_url=${3}
  local vtxos=${4}
  local callback_pg=NULL
  local id

  if [ -z "${label}" ]; then
    echo '{"error":{"code":-32602,"message":"label is required"}}'
    return 1
  fi
  [ -n "${callback_url}" ] && callback_pg="'$(sql_quote "${callback_url}")'"
  if ! id=$(sql "INSERT INTO ark_job (kind, label, callback_url, vtxos, history_floor, wallet_generation, status)"\
" VALUES ('${kind}', '$(sql_quote "${label}")', ${callback_pg}, '$(sql_quote "${vtxos}")', ${5}, '${6}', 'pending')"\
" ON CONFLICT DO NOTHING RETURNING id"); then
    echo '{"error":{"code":-32002,"message":"Could not record Ark job"}}'
    return 1
  fi
  if [ -z "${id}" ]; then
    id=$(sql "SELECT id FROM ark_job WHERE label='$(sql_quote "${label}")'") || {
      echo '{"error":{"code":-32002,"message":"Could not record Ark job"}}'
      return 1
    }
    [ -n "${id}" ] && return 2
    return 3
  fi
  printf '%s' "${id}"
}

# ark_job_busy <generation>
ark_job_busy() {
  local label
  label=$(sql "SELECT label FROM ark_job WHERE kind='board' AND status='pending' AND movement_id IS NULL AND wallet_generation='${1}'") || label=
  jq -cn --arg l "${label}" '{error: {code: -32000,
    message: "Another Ark board has no movement yet; nothing was sent. Retry once ark_getjob shows its movementId or status.",
    data: {"label": (if $l == "" then null else $l end)}}}'
}

ark_request_refused() {
  [ "${1}" -eq 2 ] || return 1
  ark_database_locked "${2}" && return 1
  case "$(barkd_http_code)" in
    408|409|429) return 1 ;;
    4[0-9][0-9]) return 0 ;;
    500)
      # Scuttle 1.0.0 bark-rest maps anyhow::Error from bark::Wallet to HTTP 500.
      # Only treat explicit, deterministic pre-broadcast validation/balance errors
      # as refusals; transport, lock, or unknown errors stay outcome-unknown.
      printf '%s' "${2}" | jq -r '.message // .error // empty' 2>/dev/null | grep -Eiq \
        'insufficient money available|not enough money|below minimum|above maximum|dust|invalid destination|invalid address|invalid arkoor address|invalid vtxo|vtxo not found|no vtxos|no spendable|not spendable|already spent|not valid for configured network|invalid invoice|invoice expired|invoice is already paid|cannot create arkoor'
      return $?
      ;;
    *) return 1 ;;
  esac
}

ark_job_unknown() {
  jq -cn --argjson id "${1}" --arg job_label "${2}" \
    '{id: $id, label: $job_label, status: "pending", error: {code: -32001,
      message: "Ark job outcome is unknown. Cyphernode finds it in the wallet history; check ark_getjob with the original label."}}'
}

# ark_job_fail <job id> <barkd_call rc> <barkd body> <label>
ark_job_fail() {
  if ! ark_request_refused "${2}" "${3}"; then
    ark_job_unknown "${1}" "${4}"
    return 1
  fi
  local message
  message=$(printf '%s' "${3}" | jq -r '.message // .error // "request failed"' 2>/dev/null)
  [ -z "${message}" ] && message="barkd unreachable"
  if ! sql "UPDATE ark_job SET status='failed', error='$(sql_quote "${message}")' WHERE id=${1} AND status='pending'" > /dev/null; then
    ark_job_unknown "${1}" "${4}"
    return 1
  fi
  barkd_error "${2}" "${3}"
}

ark_getjob() {
  trace "Entering ark_getjob(${1})..."

  local row
  row=$(sql_json "SELECT id, kind, label, status, txid, movement_id, vtxos, callback_url, calledback, error FROM ark_job WHERE label='$(sql_quote "${1}")'") || return 1
  if [ -z "${row}" ]; then
    echo '{"error":{"code":-32602,"message":"job not found"}}'
    return 1
  fi
  if [ -n "${2:-}" ] && [ "$(printf '%s' "${row}" | jq -r '.kind')" != "${2}" ]; then
    echo '{"error":{"code":-32000,"message":"Label already belongs to another Ark job"}}'
    return 1
  fi
  ark_job_row_json "${row}"
}

# ark_job_row_json <json row from sql_json>
ark_job_row_json() {
  printf '%s' "${1}" | jq -c '
    {id: .id, kind: .kind, "label": .label, status: .status, txid: .txid,
     movementId: .movement_id, vtxos: (.vtxos | fromjson? // []),
     callbackURL: .callback_url, calledback: .calledback, error: .error}'
}

# Lightning through the Ark wallet. barkd asks the Ark server's node to pay
# or to hold an inbound HTLC; the proxy only asks and observes. Amounts in
# the requests and replies are in millisatoshis, as in ln_pay and
# ln_create_invoice.

ark_is_bolt11() {
  jq -en --arg s "${1}" '$s | test("\\Aln(bc|tb|tbs|bcrt)([1-9][0-9]*[munp]?)?1[ac-hj-np-z02-9]+\\z"; "i")' > /dev/null
}

ark_is_payment_hash() {
  [ "${#1}" -eq 64 ] || return 1
  case "${1}" in *[!0-9a-f]*) return 1 ;; esac
}

# ark_bolt11_amount_msat <bolt11>
# The amount from the human-readable part; nothing for an amount-less invoice.
# Returns 1 for malformed amounts, sub-millisatoshi picobitcoin amounts, or
# amounts exceeding 21M BTC.
ark_bolt11_amount_msat() {
  local hrp amount unit msat

  hrp=${1%1*}
  hrp=$(printf '%s' "${hrp}" | tr 'A-Z' 'a-z' | sed -E 's/^ln(bcrt|tbs|tb|bc)//')
  [ -n "${hrp}" ] || return 0
  case "${hrp}" in
    *[munp]) amount=${hrp%?}; unit=${hrp#"${amount}"} ;;
    *) amount=${hrp}; unit= ;;
  esac
  case "${amount}" in
    ''|0*|*[!0-9]*) return 1 ;;
  esac
  # Cap digit length before shell arithmetic to avoid 64-bit signed overflow.
  [ "${#amount}" -le 18 ] || return 1
  case "${unit}" in
    m) [ "${amount}" -le 21000000000 ] || return 1; msat=$((amount * 100000000)) ;;
    u) [ "${amount}" -le 21000000000000 ] || return 1; msat=$((amount * 100000)) ;;
    n) [ "${amount}" -le 21000000000000000 ] || return 1; msat=$((amount * 100)) ;;
    p)
      [ "$((amount % 10))" -eq 0 ] || return 1
      [ "${amount}" -le 2100000000000000000 ] || return 1
      msat=$((amount / 10))
      ;;
    '') [ "${amount}" -le 21000000 ] || return 1; msat=$((amount * 100000000000)) ;;
    *) return 1 ;;
  esac
  printf '%s' "${msat}"
}

# The newest Lightning send for the hash after the optional attempt floor.
ark_ln_find_send_movement() {
  local path=/history
  local history
  [ -n "${2:-}" ] && path="/history?type=invoice&value=${2}"
  history=$(ark_barkd_read "${path}") || return 1
  printf '%s' "${history}" | jq -c --arg h "${1}" --arg i "${2:-}" --argjson floor "${3:-null}" '
    if type != "array" then error("invalid wallet history") else . end
    | (map(select(.id > ($floor // -1) and .subsystem.name == "bark.lightning_send"
        and .metadata.payment_hash == $h))
       | max_by([($floor == null and .status == "successful"), .id])) as $native
    | if $floor == null and $native.status != "successful" and $native.status != "pending" and any(.[];
      .subsystem.name != "bark.lightning_send" and (.status == "successful" or .status == "pending")
      and any(.sent_to[]?; .destination.type == "invoice" and .destination.value == $i))
    then error("prior payment to this invoice requires reconciliation")
    else $native // empty end'
}

# ark_ln_send_reply <status> <payment hash> <destination> <amount msat> [movement json] [already paid]
ark_ln_send_reply() {
  printf '%s' "${5:-null}" | jq -c --arg s "${1}" --arg h "${2}" --arg d "${3}" --arg a "${4}" --arg ap "${6:-}" '
    {status: $s, payment_hash: (if $h == "" then null else $h end),
     payment_preimage: (.metadata.payment_preimage? // null),
     amount_msat: (if ((.sent_to? // []) | length) > 0 then .sent_to[0].amount_sat * 1000 elif $a == "" then null else ($a | tonumber) end),
     amount_sent_msat: (if ((.sent_to? // []) | length) > 0 then (.sent_to[0].amount_sat + (.offchain_fee_sat // 0)) * 1000 else null end),
     movementId: (.id? // null), destination: $d}
    + (if $ap == "true" then {already_paid: true} else {} end)'
}

# ark_ln_send_finish <payment hash> <complete|failed> [movement id]
# While a send is pending, movement_id holds the last movement seen before
# submission. A terminal movement replaces that floor only if it is newer;
# a floor from another wallet generation does not compare.
ark_ln_send_finish() {
  [ -n "${1}" ] || return 0
  case "${2}" in complete|failed) ;; *) return 1 ;; esac
  case "${3:-}" in *[!0-9]*) return 1 ;; esac
  sql "UPDATE ark_ln_send SET status='${2}', movement_id=${3:-NULL}, wallet_generation='${ARK_GENERATION:-}',"\
" published=(COALESCE(event_message, '') = '')"\
" WHERE payment_hash='$(sql_quote "${1}")' AND status='pending'"\
" AND (${3:-NULL} IS NULL OR movement_id IS NULL OR wallet_generation <> '${ARK_GENERATION:-}' OR movement_id < ${3:-NULL})" > /dev/null
}

# Called under the callback worker's lock. MQTT QoS 1 acknowledges delivery
# to the broker, so a failed send remains in the outbox for another attempt.
ark_ln_publish_pending() {
  local rows row id payload failed=0
  rows=$(sql_json "SELECT id, payment_hash, movement_id, status, event_message FROM ark_ln_send
    WHERE NOT published AND status IN ('complete', 'failed') ORDER BY id") || return 1
  local IFS="
"
  for row in ${rows}; do
    id=$(printf '%s' "${row}" | jq -er '.id | numbers | select(. > 0 and floor == .)') || return 1
    if [ "$(printf '%s' "${row}" | jq -r '.event_message // empty')" ]; then
      payload=$(printf '%s' "${row}" | jq -c '{payment_hash, movementId: .movement_id, status, eventMessage: .event_message}') || return 1
      if ! mosquitto_pub -h broker -t ark_lnpay -m "${payload}" -q 1; then
        failed=1
        continue
      fi
    fi
    sql "UPDATE ark_ln_send SET published=true WHERE id=${id} AND status IN ('complete', 'failed')" > /dev/null || failed=1
  done
  return "${failed}"
}

ark_url_decode() {
  local s=${1} out='' rest c1 r1 c2 hex
  while :; do
    case "${s}" in
      *%[0-9a-fA-F][0-9a-fA-F]*)
        out="${out}${s%%\%*}"
        rest=${s#*%}
        c1=${rest%${rest#?}}
        r1=${rest#?}
        c2=${r1%${r1#?}}
        s=${r1#?}
        hex="${c1}${c2}"
        [ "${hex}" = "00" ] && return 1
        out="${out}$(printf "\\$(printf '%03o' "0x${hex}")")"
        ;;
      *)
        out="${out}${s}"
        break
        ;;
    esac
  done
  printf '%s' "${out}"
}

ark_ln_publish_pending_locked() {
  (
    flock --timeout 5 8 || exit 1
    ark_ln_publish_pending
  ) 8>"${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}/ark-callbacks.lock"
}

ark_ln_send_begin() {
  sql "INSERT INTO ark_ln_send (payment_hash, destination, event_message, status, movement_id, wallet_generation)"\
" VALUES ('$(sql_quote "${1}")', '$(sql_quote "${2}")', ${3}, 'pending', ${4}, '${ARK_GENERATION:-}')"\
" ON CONFLICT (payment_hash) DO UPDATE SET destination=EXCLUDED.destination, event_message=EXCLUDED.event_message,"\
" status='pending', movement_id=EXCLUDED.movement_id, wallet_generation=EXCLUDED.wallet_generation, published=false"\
" WHERE ark_ln_send.status='failed' AND ark_ln_send.published RETURNING id"
}

# ark_lnpay: {"destination":"lnbc...","expected_msatoshi":"40000000","expected_description":"order #1","eventMessage":"eyJ..."}
#
# Like ln_pay: the amount and description are checked against the invoice,
# an invoice already paid or being paid is reported instead of paid again,
# and the call waits up to 85 seconds for the outcome. An amount-less
# invoice is paid for expected_msatoshi.
#
# Only BOLT11 invoices: their payment hash is known before barkd is called,
# so the payment is recorded first and can always be followed. A reusable
# destination (offer, Lightning address, LNURL) gets its invoice inside
# barkd's call, and a lost reply would leave that payment untracked.
#
# The invoice amount comes from the bolt11 human-readable part. With the
# lightning feature, Cyphernode's own CLN also decodes the invoice for the
# description check and the payment hash; without it, the description is
# not checked and barkd decodes the payment hash.
ark_lnpay() (
  trace "Entering ark_lnpay()..."

  local request=${1}
  local destination expected_msatoshi expected_description event_message
  local bolt11 invoice_msat amount_sat payment_hash decoded description event_pg
  local connected movement response returncode message body insufficient=
  local deadline status send attempt_floor=-1 attempt_id prior_status

  destination=$(printf '%s' "${request}" | jq -r '.destination // .bolt11 // empty')
  expected_msatoshi=$(printf '%s' "${request}" | jq -r '.expected_msatoshi // .expectedMsatoshi // empty')
  expected_description=$(printf '%s' "${request}" | jq -r '.expected_description // .expectedDescription // empty')
  event_message=$(printf '%s' "${request}" | jq -r '.eventMessage // empty')

  if [ -z "${destination}" ]; then
    echo '{"error":{"code":-32602,"message":"destination is required"}}'
    return 1
  fi
  if ! ark_is_bolt11 "${destination}"; then
    echo '{"error":{"code":-32602,"message":"destination must be a BOLT11 invoice"}}'
    return 1
  fi
  case "${expected_msatoshi}" in
    *[!0-9]*|0*)
      echo '{"error":{"code":-32602,"message":"expected_msatoshi must be a positive integer number of millisatoshis"}}'
      return 1
      ;;
  esac
  ARK_GENERATION=$(ark_wallet_generation) || {
    echo '{"error":{"code":-32002,"message":"Ark wallet generation unreadable; nothing was sent"}}'
    return 1
  }

  bolt11=$(printf '%s' "${destination}" | tr 'A-Z' 'a-z')
  destination=${bolt11}
  if ! invoice_msat=$(ark_bolt11_amount_msat "${bolt11}"); then
    echo '{"error":{"code":-32602,"message":"invalid bolt11 invoice amount"}}'
    return 1
  fi
  payment_hash=
  if [ "${FEATURE_LIGHTNING}" = "true" ]; then
    decoded=$(ln_call_lightningd decode "${bolt11}")
    if [ "$?" -ne 0 ] || [ "$(printf '%s' "${decoded}" | jq -r '.valid')" = "false" ]; then
      echo '{"error":{"code":-32602,"message":"invalid bolt11 invoice"}}'
      return 1
    fi
    payment_hash=$(printf '%s' "${decoded}" | jq -r '.payment_hash // empty')
    description=$(printf '%s' "${decoded}" | jq -r '.description // empty')
    if [ -n "${expected_description}" ] && [ "${expected_description}" != "${description}" ]; then
      trace "[ark_lnpay] expected_description does not match the invoice"
      echo '{"error":{"code":-32602,"message":"expected_description does not match the invoice description"}}'
      return 1
    fi
  fi

  # Serialize the history check and payment submission for this invoice using
  # 256 fixed lock slots under ARK_LOCK_DIR (prevents unbounded inode growth).
  local lock_key lock_slot
  lock_key=${payment_hash:-$(printf '%s' "${bolt11}" | sha256sum | cut -d ' ' -f1)}
  case "${lock_key}" in
    *[!0-9a-f]*|'') lock_key=$(printf '%s' "${lock_key}" | sha256sum | cut -d ' ' -f1) ;;
  esac
  lock_slot=$(printf '%s' "${lock_key}" | cut -c1-2)
  exec 9>"${ARK_LOCK_DIR:-${DB_PATH:-/tmp}}/ark_lnpay.slot.${lock_slot}.lock"
  if ! flock --timeout "${ARK_LNPAY_LOCK_TIMEOUT:-90}" 9; then
    echo '{"error":{"code":-32002,"message":"another payment for this destination is still being checked"}}'
    return 1
  fi

  if [ -n "${invoice_msat}" ]; then
    if [ -n "${expected_msatoshi}" ] && [ "${expected_msatoshi}" != "${invoice_msat}" ]; then
      trace "[ark_lnpay] expected_msatoshi ${expected_msatoshi} does not match the invoice ${invoice_msat}"
      jq -cn --argjson e "${expected_msatoshi}" --argjson i "${invoice_msat}" \
        '{error: {code: -32602, message: "expected_msatoshi does not match the invoice amount", data: {expected_msatoshi: $e, invoice_msatoshi: $i}}}'
      return 1
    fi
    amount_sat=
  else
    if [ -z "${expected_msatoshi}" ]; then
      echo '{"error":{"code":-32602,"message":"expected_msatoshi is required for a destination without an amount"}}'
      return 1
    fi
    if [ "$((expected_msatoshi % 1000))" -ne 0 ]; then
      echo '{"error":{"code":-32602,"message":"expected_msatoshi must be a whole number of satoshis"}}'
      return 1
    fi
    amount_sat=$((expected_msatoshi / 1000))
  fi

  # Already paid or in flight. barkd decodes the hash of an unknown invoice.
  if [ -z "${payment_hash}" ]; then
    send=$(ark_barkd_read "/lightning/sends/${bolt11}") || {
      echo '{"error":{"code":-32001,"message":"Ark payment status unavailable; nothing was sent"}}'
      return 1
    }
    payment_hash=$(printf '%s' "${send}" | jq -r '.payment_hash // empty')
  fi
  if ! ark_is_payment_hash "${payment_hash}"; then
    echo '{"error":{"code":-32002,"message":"Could not bind invoice to its payment hash"}}'
    return 1
  fi
  movement=$(ark_ln_find_send_movement "${payment_hash}" "${bolt11}") || {
    prior_status=$(sql "SELECT status FROM ark_ln_send WHERE payment_hash='${payment_hash}'") || return 1
    case "${prior_status}" in
      complete)
        ark_ln_send_reply complete "${payment_hash}" "${destination}" "${invoice_msat:-${expected_msatoshi}}" '' true
        return 0 ;;
      pending)
        ark_ln_send_reply pending "${payment_hash}" "${destination}" "${invoice_msat:-${expected_msatoshi}}" '' true
        return 1 ;;
    esac
    echo '{"error":{"code":-32001,"message":"Ark payment history could not be verified; nothing was sent"}}'
    return 1
  }
  case "$(printf '%s' "${movement}" | jq -r '.status // empty')" in
    successful)
      ark_ln_send_reply complete "$(printf '%s' "${movement}" | jq -r '.metadata.payment_hash // empty')" "${destination}" "" "${movement}" true
      return 0
      ;;
    pending)
      ark_ln_send_reply pending "$(printf '%s' "${movement}" | jq -r '.metadata.payment_hash // empty')" "${destination}" "" "${movement}" true
      return 1
      ;;
  esac
  attempt_floor=$(printf '%s' "${movement:-null}" | jq -r '.id // -1') || return 1
  case "${attempt_floor}" in -1) ;; ''|*[!0-9]*) return 1 ;; esac

  # barkd reports a lost server connection as an invalid destination.
  connected=$(ark_barkd_read /wallet/connected)
  returncode=$?
  if [ "${returncode}" -ne 0 ]; then
    barkd_error "${returncode}" "${connected}"
    return 1
  fi
  if [ "$(printf '%s' "${connected}" | jq -r '.connected')" != "true" ]; then
    echo '{"error":{"code":-32003,"message":"Ark server not connected; nothing was sent"}}'
    return 1
  fi

  # Store the callback before barkd can accept the payment and emit a movement.
  event_pg=NULL; [ -n "${event_message}" ] && event_pg="'$(sql_quote "${event_message}")'"
  if ! attempt_id=$(ark_ln_send_begin "${payment_hash}" "${destination}" "${event_pg}" "${attempt_floor}"); then
    echo '{"error":{"code":-32002,"message":"Could not record Ark payment; nothing was sent"}}'
    return 1
  fi
  if [ -z "${attempt_id}" ]; then
    prior_status=$(sql "SELECT status FROM ark_ln_send WHERE payment_hash='${payment_hash}'") || return 1
    if [ "${prior_status}" = "failed" ]; then
      # Flush any unpublished failure event from a prior attempt and retry once.
      ark_ln_publish_pending_locked > /dev/null 2>&1 || true
      attempt_id=$(ark_ln_send_begin "${payment_hash}" "${destination}" "${event_pg}" "${attempt_floor}") || {
        echo '{"error":{"code":-32002,"message":"Could not record Ark payment; nothing was sent"}}'
        return 1
      }
      if [ -z "${attempt_id}" ]; then
        echo '{"error":{"code":-32002,"message":"Prior failed payment event is still awaiting publication; retry shortly"}}'
        return 1
      fi
    else
      case "${prior_status}" in
        complete)
          ark_ln_send_reply complete "${payment_hash}" "${destination}" "${invoice_msat:-${expected_msatoshi}}" '' true
          return 0 ;;
        pending)
          ark_ln_send_reply pending "${payment_hash}" "${destination}" "${invoice_msat:-${expected_msatoshi}}" '' true
          return 1 ;;
        *) return 1 ;;
      esac
    fi
  fi

  body=$(jq -cn --arg d "${destination}" --arg a "${amount_sat}" '{destination: $d} + (if $a == "" then {} else {amount_sat: ($a | tonumber)} end)')
  response=$(barkd_call POST /lightning/pay "${body}")
  returncode=$?
  trace "[ark_lnpay] response=${response}"
  if [ "${returncode}" -eq 1 ]; then
    # Transport failure: barkd may or may not have paid.
    echo '{"error":{"code":-32001,"message":"barkd unreachable, outcome unknown; check ark_listmovements"}}'
    return 1
  fi
  if [ "${returncode}" -ne 0 ]; then
    message=$(printf '%s' "${response}" | jq -r '.message // .error // empty' 2>/dev/null)
    if ark_is_insufficient_funds "${response}"; then
      insufficient=1
      trace "[ark_lnpay] mosquitto_pub -h broker -t insufficientfunds"
      mosquitto_pub -h broker -t insufficientfunds -m "$(jq -cn --arg m "${message}" '{method: "ark_lnpay", error: $m}')"
    fi
    if [ -n "${insufficient}" ] || ark_request_refused "${returncode}" "${response}"; then
      ark_ln_send_finish "${payment_hash}" failed || return 1
      [ -n "${event_message}" ] && ark_ln_publish_pending_locked > /dev/null 2>&1 || true
    else
      echo '{"error":{"code":-32001,"message":"Lightning payment outcome unknown; check ark_listmovements before retrying"}}'
      return 1
    fi
    barkd_error "${returncode}" "${response}"
    return 1
  fi

  # A failed send ends in state unknown once its HTLCs are revoked, so
  # failure is read from the movement.
  deadline=$(( $(date +%s) + ${ARK_LNPAY_WAIT:-85} ))
  status=pending
  movement=
  while :; do
    movement=$(ark_ln_find_send_movement "${payment_hash}" "${bolt11}" "${attempt_floor}") || movement=
    send=$(ark_barkd_read "/lightning/sends/${payment_hash}")
    if [ "$?" -eq 0 ] && [ "$(printf '%s' "${movement}" | jq -r '.status')" = "successful" ] &&
       [ "$(printf '%s' "${send}" | jq -r '.state')" = "paid" ]; then
      status=complete
      break
    fi
    case "$(printf '%s' "${movement}" | jq -r '.status // empty')" in
      failed|canceled)
        status=failed
        break
        ;;
    esac
    [ "$(date +%s)" -ge "${deadline}" ] && break
    sleep "${ARK_LNPAY_POLL:-2}"
  done
  trace "[ark_lnpay] payment_hash=${payment_hash} status=${status}"

  if [ "${status}" != "pending" ]; then
    ark_ln_send_finish "${payment_hash}" "${status}" "$(printf '%s' "${movement}" | jq -r '.id // empty')" || return 1
    [ -n "${event_message}" ] && ark_ln_publish_pending_locked > /dev/null 2>&1 || true
  fi

  ark_ln_send_reply "${status}" "${payment_hash}" "${destination}" "${invoice_msat:-${expected_msatoshi}}" "${movement}"
  [ "${status}" = "failed" ] && return 1
  return 0
)

# ark_lncreateinvoice: {"msatoshi":"30000000","label":"order-123","description":"Bull order #123","expiry":"900","callbackUrl":"...","eventMessage":"eyJ..."}
#
# Like ln_create_invoice, paid into the Ark wallet. The label is recorded
# before barkd is called so a repeated label cannot create two invoices. The
# amount received is the invoice amount minus the server's lightning_receive
# fee (see ark_getinfo); the callback reports both.
ark_lncreateinvoice() {
  trace "Entering ark_lncreateinvoice()..."

  local request=${1}
  local msatoshi label description expiry callback_url event_message
  local amount_sat callback_pg event_pg description_pg expires_pg
  local id body response returncode bolt11 decoded info payment_hash expires_at bound

  msatoshi=$(printf '%s' "${request}" | jq -r '.msatoshi // empty')
  label=$(printf '%s' "${request}" | jq -r '.label // empty')
  description=$(printf '%s' "${request}" | jq -r '.description // empty')
  expiry=$(printf '%s' "${request}" | jq -r '.expiry // empty')
  callback_url=$(printf '%s' "${request}" | jq -r '.callbackUrl // .callbackURL // empty')
  if [ -n "${callback_url}" ] && ! ark_is_valid_callback_url "${callback_url}"; then
    echo '{"error":{"code":-32602,"message":"Invalid callbackURL"}}'
    return 1
  fi
  event_message=$(printf '%s' "${request}" | jq -r '.eventMessage // empty')

  case "${msatoshi}" in
    ''|*[!0-9]*|0*)
      echo '{"error":{"code":-32602,"message":"msatoshi must be a positive integer number of millisatoshis"}}'
      return 1
      ;;
  esac
  if [ "$((msatoshi % 1000))" -ne 0 ]; then
    echo '{"error":{"code":-32602,"message":"msatoshi must be a whole number of satoshis"}}'
    return 1
  fi
  amount_sat=$((msatoshi / 1000))
  if [ -z "${label}" ]; then
    echo '{"error":{"code":-32602,"message":"label is required"}}'
    return 1
  fi
  case "${expiry}" in
    *[!0-9]*|0*)
      echo '{"error":{"code":-32602,"message":"expiry must be a positive integer number of seconds"}}'
      return 1
      ;;
  esac

  callback_pg=NULL; [ -n "${callback_url}" ] && callback_pg="'$(sql_quote "${callback_url}")'"
  event_pg=NULL; [ -n "${event_message}" ] && event_pg="'$(sql_quote "${event_message}")'"
  description_pg=NULL; [ -n "${description}" ] && description_pg="'$(sql_quote "${description}")'"
  id=$(sql "INSERT INTO ark_ln_invoice (label, amount_sat, description, callback_url, event_message, status)"\
" VALUES ('$(sql_quote "${label}")', ${amount_sat}, ${description_pg}, ${callback_pg}, ${event_pg}, 'unpaid')"\
" ON CONFLICT (label) DO NOTHING RETURNING id") || return 1
  if [ -z "${id}" ]; then
    echo '{"error":{"code":-32000,"message":"duplicate label"}}'
    return 1
  fi

  body=$(jq -cn --argjson a "${amount_sat}" --arg d "${description}" --arg e "${expiry}" \
    '{amount_sat: $a} + (if $d == "" then {} else {description: $d} end) + (if $e == "" then {} else {expiry_secs: ($e | tonumber)} end)')
  response=$(barkd_call POST /lightning/receives/invoice "${body}")
  returncode=$?
  trace "[ark_lncreateinvoice] response=${response}"
  if [ "${returncode}" -ne 0 ]; then
    if ark_request_refused "${returncode}" "${response}"; then
      sql "DELETE FROM ark_ln_invoice WHERE id=${id}" > /dev/null || return 1
      barkd_error "${returncode}" "${response}"
    else
      echo '{"error":{"code":-32001,"message":"Invoice creation outcome is unknown; retain the original label"}}'
    fi
    return 1
  fi
  bolt11=$(printf '%s' "${response}" | jq -r '.invoice // empty')
  if ! ark_is_bolt11 "${bolt11}"; then
    echo '{"error":{"code":-32001,"message":"Barkd did not return a valid invoice"}}'
    return 1
  fi

  # With the lightning feature, Cyphernode's own CLN decodes the invoice:
  # the payment hash and the exact expiry, which barkd caps at the server's.
  # Without it, barkd's receive status gives the payment hash and the
  # expiry is the one requested.
  payment_hash=
  expires_at=
  if [ "${FEATURE_LIGHTNING}" = "true" ]; then
    decoded=$(ln_call_lightningd decode "${bolt11}")
    payment_hash=$(printf '%s' "${decoded}" | jq -r '.payment_hash // empty')
    expires_at=$(printf '%s' "${decoded}" | jq -r 'if .created_at and .expiry then .created_at + .expiry else empty end')
  fi
  if ! ark_is_payment_hash "${payment_hash}"; then
    info=$(ark_barkd_read "/lightning/receives/${bolt11}")
    payment_hash=$(printf '%s' "${info}" | jq -r '.payment_hash // empty')
  fi
  if ! ark_is_payment_hash "${payment_hash}"; then
    echo '{"error":{"code":-32002,"message":"Could not bind the Ark invoice to a durable payment hash"}}'
    return 1
  fi
  if [ -z "${expires_at}" ]; then
    expires_at=$(( $(date +%s) + ${expiry:-3600} ))
  fi

  expires_pg=NULL; [ -n "${expires_at}" ] && expires_pg=${expires_at}
  if ! bound=$(sql "UPDATE ark_ln_invoice SET bolt11='$(sql_quote "${bolt11}")', payment_hash='${payment_hash}', expires_at=${expires_pg} WHERE id=${id} RETURNING id") || [ "${bound}" != "${id}" ]; then
    echo '{"error":{"code":-32002,"message":"Could not durably bind the Ark invoice"}}'
    return 1
  fi

  jq -cn --argjson id "${id}" --arg lbl "${label}" --arg b "${bolt11}" --arg h "${payment_hash}" --argjson msat "${msatoshi}" \
    --arg d "${description}" --arg x "${expires_at}" --arg cb "${callback_url}" \
    '{id: $id, "label": $lbl, bolt11: $b, payment_hash: (if $h == "" then null else $h end), msatoshi: $msat, amount_msat: $msat,
      description: (if $d == "" then null else $d end), status: "unpaid",
      expires_at: (if $x == "" then null else ($x | tonumber) end), callbackUrl: (if $cb == "" then null else $cb end)}'
}

ark_lngetinvoice() {
  trace "Entering ark_lngetinvoice(${1})..."

  local row bolt11 info state

  row=$(sql_json "SELECT id, label, bolt11, payment_hash, amount_sat, description, expires_at, callback_url, event_message,"\
" status, movement_id, received_sat, fee_sat, calledback FROM ark_ln_invoice WHERE label='$(sql_quote "${1}")'") || {
    echo '{"error":{"code":-32002,"message":"Could not read Ark invoice"}}'
    return 1
  }
  if [ -z "${row}" ]; then
    echo '{"error":{"code":-32602,"message":"invoice not found"}}'
    return 1
  fi

  # barkd reports state "settled" on paid receives and forgets canceled ones.
  bolt11=$(printf '%s' "${row}" | jq -r '.bolt11 // empty')
  state=null
  if [ -n "${bolt11}" ]; then
    info=$(ark_barkd_read "/lightning/receives/${bolt11}") && state=$(printf '%s' "${info}" | jq -c '.state')
  fi

  printf '%s' "${row}" | jq -c --argjson state "${state:-null}" '
    {id: .id, "label": .label, bolt11: .bolt11, payment_hash: .payment_hash, msatoshi: (.amount_sat * 1000), amount_msat: (.amount_sat * 1000),
     description: .description, status: .status, expires_at: .expires_at, callbackUrl: .callback_url, eventMessage: .event_message,
     movementId: .movement_id, amount_received_msat: (if .received_sat then .received_sat * 1000 else null end), fee_sat: .fee_sat,
     calledback: .calledback, receive_state: $state}'
}
