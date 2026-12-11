#!/bin/sh

. ./trace.sh

notify_web() {
  trace "Entering notify_web()..."

  local url=${1}
  local tor=${3:-}

  # Let's encode the body to base64 so we won't have to escape the special chars...
  local body=$(printf '%s' "${2}" | base64 | tr -d '\n')

  local returncode
  local response
  local http_code
  local curl_code
  local msg

  if [ "${tor}" = "true" ] || [ "${tor}" = "false" ]; then
    msg=$(jq -cn --arg rt "response/$$" --arg u "${url}" --arg b "${body}" --argjson t "${tor}" \
      '{"response-topic": $rt, cmd: "web", url: $u, body: $b, tor: $t}')
  else
    msg=$(jq -cn --arg rt "response/$$" --arg u "${url}" --arg b "${body}" \
      '{"response-topic": $rt, cmd: "web", url: $u, body: $b}')
  fi

  # We use the pid as the response-topic, so there's no conflict in responses.
  trace "[notify_web] mosquitto_rr -h broker -W 21 -t notifier -e \"response/$$\" -m \"${msg}\""
  response=$(mosquitto_rr -h broker -W 21 -t notifier -e "response/$$" -m "${msg}")
  returncode=$?
  trace_rc ${returncode}

  # The response looks like this: {"curl_code":0,"http_code":200,"body":"..."} where the body
  # is the base64(response body) but we don't need the response content here.
  trace "[notify_web] response=${response}"
  curl_code=$(printf '%s' "${response}" | jq -r '.curl_code // empty' 2>/dev/null)
  trace "[notify_web] curl_code=${curl_code}"
  http_code=$(printf '%s' "${response}" | jq -r '.http_code // empty' 2>/dev/null)
  trace "[notify_web] http_code=${http_code}"

  printf '%s\n' "${response}"

  case "${curl_code}" in ''|*[!0-9]*) return 1 ;; esac
  case "${http_code}" in ''|*[!0-9]*) return 1 ;; esac

  if [ "${curl_code}" -eq 0 ] && [ "${returncode}" -eq 0 ]; then
    if [ "${http_code}" -ge 200 ] && [ "${http_code}" -lt 400 ]; then
      return 0
    else
      return 1
    fi
  else
    return 1
  fi

}
