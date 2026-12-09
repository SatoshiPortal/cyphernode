#!/bin/sh

. ./trace.sh

web() {
  trace "Entering web()..."

  local msg=${1}
  local url
  local body
  local tor
  local returncode
  local response
  local result

  trace "[web] msg=${msg}"
  url=$(printf '%s' "${msg}" | jq -r '.url // empty')
  trace "[web] url=${url}"

  body=$(printf '%s' "${msg}" | jq -er '.body')
  # jq -e will have a return code of 1 if the supplied tag is null.
  if [ "$?" -eq "0" ]; then
    # body tag not null, so it's a POST
    # The body field has been based-64 to avoid dealing with escaping special chars
    body=$(printf '%s' "${body}" | base64 -d)
    trace "[web] body=${body}"
  else
    body=
    trace "[web] no body, GET request"
  fi

  tor=$(printf '%s' "${msg}" | jq -er '.tor')
  # jq -e will have a return code of 1 if the supplied tag is null.
  if [ "$?" -ne "0" ]; then
    # tor tag null
    tor=false
  fi
  trace "[web] tor=${tor}"

  response=$(curl_it "${url}" "${body}" "${tor}")
  returncode=$?
  trace_rc ${returncode}

  printf '%s\n' "${response}"

  return ${returncode}
}

curl_it() {
  trace "Entering curl_it()..."

  local url=${1}
  local data=${2}
  local tor=${3}
  local returncode
  local response
  local rnd=$(dd if=/dev/urandom bs=5 count=1 2>/dev/null | xxd -pc 5)
  local curlUserPassword

  if [ -z "${url}" ]; then
    printf '{"curl_code":3,"http_code":0,"body":""}\n'
    return 1
  fi

  if [ "${tor}" = "true" ] && [ -n "${TOR_HOST}" ]; then
    # If we want to use tor and the tor host config exists
    tor="--socks5-hostname ${TOR_HOST}:${TOR_PORT}"
  else
    tor=""
  fi

  # Add basic auth if configured
  if [ -n "${CURL_USER}" ] && [ -n "${CURL_PASSWORD}" ]; then
    curlUserPassword="--user ${CURL_USER}:${CURL_PASSWORD}"
  else
    curlUserPassword=""
  fi

  if [ -n "${data}" ]; then
    trace "[curl_it] curl ${tor} ${curlUserPassword} -o webresponse-${rnd} -m 20 -w \"%{http_code}\" -H \"Content-Type: application/json\" -H \"X-Forwarded-Proto: https\" -d \"${data}\" -k -- \"${url}\""
    rc=$(curl ${tor} ${curlUserPassword} -o "webresponse-${rnd}" -m 20 -w "%{http_code}" -H "Content-Type: application/json" -H "X-Forwarded-Proto: https" -d "${data}" -k -- "${url}")
    returncode=$?
  else
    trace "[curl_it] curl ${tor} ${curlUserPassword} -o webresponse-${rnd} -m 20 -w \"%{http_code}\" -k -- \"${url}\""
    rc=$(curl ${tor} ${curlUserPassword} -o "webresponse-${rnd}" -m 20 -w "%{http_code}" -k -- "${url}")
    returncode=$?
  fi
  trace "[curl_it] HTTP return code=${rc}"
  trace_rc ${returncode}

  if [ "${returncode}" -eq "0" ] && [ -f "webresponse-${rnd}" ]; then
    response=$(base64 "webresponse-${rnd}" | tr -d '\n')
  else
    response=
  fi
  rm -f "webresponse-${rnd}"
  # When curl is unable to connect, http_code is "000" which is not a valid JSON number
  rc=$(printf '%s' "${rc}" | sed 's/^0*//')
  case "${rc}" in ''|*[!0-9]*) rc=0 ;; esac
  response="{\"curl_code\":${returncode},\"http_code\":${rc},\"body\":\"${response}\"}"

  printf '%s\n' "${response}"

  if [ "${returncode}" -eq "0" ]; then
    if [ "${rc}" -ge "200" ] && [ "${rc}" -lt "400" ]; then
      return 0
    else
      return 1
    fi
  else
    return 1
  fi
}
