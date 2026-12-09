#!/bin/sh
#
# Starts barkd and creates its wallet on first boot.
#
# Environment (set by Cyphernode's barkd.env):
#   ARK_SERVER_URL      Ark server (captaind) URL, required
#   ARK_NETWORK         mainnet | signet | regtest
#   BITCOIND_RPC_URL    http://bitcoin:8332
#   BITCOIND_RPC_USER   RPC user
#   BITCOIND_RPC_PASS   RPC password
#   BARKD_DATADIR       wallet datadir, default /barkd/data
#   BARKD_TOKEN_DIR     where the bearer token is copied for the proxy, default /barkd/token
#   BARKD_BIND_PORT     default 3000
#   BARKD_WAIT_FOR_BITCOIN  wait for Cyphernode's bitcoin container, default true
#   BARKD_RESTORE_FILE  restore request read when there is no wallet yet,
#                       default restore.json next to the datadir

set -eu
umask 077

DATADIR="${BARKD_DATADIR:-/barkd/data}"
TOKEN_DIR="${BARKD_TOKEN_DIR:-/barkd/token}"
RESTORE_FILE="${BARKD_RESTORE_FILE:-$(dirname "${DATADIR}")/restore.json}"
PORT="${BARKD_BIND_PORT:-3000}"
API="http://127.0.0.1:${PORT}/api/v1"
MONITOR=/container_monitor

export BARKD_DATADIR="${DATADIR}"

log() {
  echo "[$(date +%Y-%m-%dT%H:%M:%S%z)] [barkd] $1"
}

[ -d "${MONITOR}" ] && rm -f "${MONITOR}/barkd_ready"

if [ -z "${ARK_SERVER_URL:-}" ]; then
  log "ARK_SERVER_URL is not set, refusing to start"
  exit 1
fi

mkdir -p "${DATADIR}" "${TOKEN_DIR}"

# One bearer token per datadir. The proxy reads the copy in TOKEN_DIR, so the
# wallet files themselves are never mounted anywhere else.
if [ ! -f "${DATADIR}/auth_token" ]; then
  log "generating auth token"
  barkd secret refresh > /dev/null
fi
cp "${DATADIR}/auth_token" "${TOKEN_DIR}/auth_token.tmp"
chmod 0600 "${TOKEN_DIR}/auth_token.tmp"
mv "${TOKEN_DIR}/auth_token.tmp" "${TOKEN_DIR}/auth_token"
TOKEN=$(cat "${DATADIR}/auth_token")

if [ "${BARKD_WAIT_FOR_BITCOIN:-true}" = "true" ]; then
  while [ ! -f "${MONITOR}/bitcoin_ready" ]; do log "bitcoin not ready"; sleep 10; done
  log "bitcoin ready"
fi

# Every round attempt locks and unlocks the coins it uses, and bark keeps
# every one of those state rows and scans them all on each coin lookup. A
# wallet that fails rounds for a while slows down until it cannot join one
# at all. Only the latest row per coin is ever read, so the rest go at each
# start, while barkd is not running.
prune_vtxo_state() {
  local db="${DATADIR}/db.sqlite" before after
  [ -f "${db}" ] || return 0
  before=$(sqlite3 "${db}" 'SELECT count(*) FROM bark_vtxo_state' 2>/dev/null) || return 0
  if ! sqlite3 "${db}" 'DELETE FROM bark_vtxo_state WHERE id NOT IN (SELECT MAX(id) FROM bark_vtxo_state GROUP BY vtxo_id);'; then
    log "coin state history not pruned"
    return 0
  fi
  after=$(sqlite3 "${db}" 'SELECT count(*) FROM bark_vtxo_state')
  if [ "${before}" -gt "${after}" ]; then
    sqlite3 "${db}" 'VACUUM;' || log "coin state vacuum failed"
  fi
  log "coin state history: ${before} rows, ${after} kept"
}

prune_vtxo_state

barkd --host 0.0.0.0 --port "${PORT}" &
BARKD_PID=$!

trap 'kill -TERM ${BARKD_PID} 2>/dev/null; wait ${BARKD_PID}' TERM INT

api() {
  # $1 method, $2 path, $3 body (optional)
  if [ -n "${3:-}" ]; then
    printf 'header = "Authorization: Bearer %s"\n' "${TOKEN}" | \
      curl -s -f -K - -X "$1" -H "Content-Type: application/json" \
        --data "$3" "${API}$2"
  else
    printf 'header = "Authorization: Bearer %s"\n' "${TOKEN}" | \
      curl -s -f -K - -X "$1" "${API}$2"
  fi
}

until curl -s -f "http://127.0.0.1:${PORT}/ping" > /dev/null; do
  kill -0 ${BARKD_PID} 2>/dev/null || { log "barkd exited during startup"; exit 1; }
  sleep 2
done
log "barkd is up"

# A wallet created while bitcoind is still syncing starts at that old height
# and then fetches every later block before its on-chain calls answer.
wait_for_sync() {
  local info
  while :; do
    info=$(printf 'user = "%s:%s"\n' "${BITCOIND_RPC_USER}" "${BITCOIND_RPC_PASS}" | \
      curl -s -K - -H "Content-Type: application/json" \
        --data '{"jsonrpc":"1.0","id":"barkd","method":"getblockchaininfo","params":[]}' "${BITCOIND_RPC_URL}" \
      | jq -r '.result | select(. != null) | "\(.initialblockdownload) \(.blocks)/\(.headers)"')
    case "${info}" in
      false*) return 0 ;;
      "") log "bitcoind not answering, waiting" ;;
      *) log "bitcoind syncing (${info#* }), waiting before creating the wallet" ;;
    esac
    sleep 60
  done
}

stop_barkd() {
  kill -TERM ${BARKD_PID} 2>/dev/null
  wait ${BARKD_PID} || true
  exit 1
}

fingerprint=$(api GET /wallet | jq -r '.fingerprint // empty')
if [ -z "${fingerprint}" ]; then
  # A restore file makes this start recreate the wallet from its seed
  # instead of creating a new one: {"mnemonic":"...","birthday_height":N}.
  restore='{}'
  if [ -e "${RESTORE_FILE}" ]; then
    if ! restore=$(jq -ce '{mnemonic: (.mnemonic | strings | select(length > 0))}
        + (if .birthday_height == null then {} else {birthday_height: (.birthday_height | numbers | select(. >= 0 and floor == .))} end)' "${RESTORE_FILE}"); then
      log "${RESTORE_FILE} needs a non-empty mnemonic and an optional non-negative integer birthday_height"
      stop_barkd
    fi
  fi
  wait_for_sync
  if [ "${restore}" = '{}' ]; then
    log "no wallet found, creating one on ${ARK_NETWORK:-mainnet} against ${ARK_SERVER_URL}"
  else
    log "no wallet found, restoring the seed in ${RESTORE_FILE} on ${ARK_NETWORK:-mainnet} against ${ARK_SERVER_URL}"
  fi
  if [ -s "${DATADIR}/config.toml" ]; then
    # A rendered config already supplies the Ark server and chain source.
    # Bark rejects a create request that supplies both that file and flags.
    request=$(jq -cn --arg network "${ARK_NETWORK:-mainnet}" --argjson restore "${restore}" '{network: $network} + $restore')
  else
    request=$(jq -cn \
      --arg ark "${ARK_SERVER_URL}" \
      --arg network "${ARK_NETWORK:-mainnet}" \
      --arg bitcoind "${BITCOIND_RPC_URL}" \
      --arg user "${BITCOIND_RPC_USER}" \
      --arg pass "${BITCOIND_RPC_PASS}" \
      --argjson restore "${restore}" \
      '{ark_server: $ark, network: $network,
        chain_source: {bitcoind: {bitcoind: $bitcoind, bitcoind_auth: {"user-pass": {user: $user, pass: $pass}}}}}
       + $restore')
  fi
  if ! api POST /wallet/create "${request}" > /dev/null; then
    log "wallet creation failed"
    stop_barkd
  fi
  # Movement ids start over in a new wallet database. Publish the new
  # generation only once wallet creation succeeds so a failed attempt does
  # not disturb the previous generation marker.
  od -An -N16 -tx1 /dev/urandom | tr -d ' \n' > "${TOKEN_DIR}/wallet_generation.tmp"
  mv "${TOKEN_DIR}/wallet_generation.tmp" "${TOKEN_DIR}/wallet_generation"
  if [ "${restore}" != '{}' ]; then
    rm -f "${RESTORE_FILE}"
  fi
  fingerprint=$(api GET /wallet | jq -r '.fingerprint // empty')
  log "wallet created, fingerprint ${fingerprint}"
  log "back up ${DATADIR} now; it holds the wallet seed"
else
  if [ -e "${RESTORE_FILE}" ]; then
    log "wallet ${fingerprint} already exists, ${RESTORE_FILE} not used"
  fi
  log "wallet ${fingerprint} loaded"
fi

wait ${BARKD_PID}
