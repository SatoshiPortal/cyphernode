#!/bin/sh
#
#
#
#

. ./db/config.sh
. ./sendtobitcoinnode.sh
. ./callbacks_job.sh
. ./watchrequest.sh
. ./unwatchrequest.sh
. ./getactivewatches.sh
. ./blockchainrpc.sh
. ./responsetoclient.sh
. ./trace.sh
. ./manage_missed_conf.sh
. ./walletoperations.sh
. ./bitcoin.sh
. ./call_lightningd.sh
. ./ots.sh
. ./batching.sh
. ./elements.sh
. ./elements_callbacks_job.sh
. ./elements_watchrequest.sh
. ./elements_unwatchrequest.sh
. ./elements_confirmation.sh
. ./elements_blockchainrpc.sh
. ./elements_manage_missed_conf.sh
. ./elements_walletoperations.sh
. ./elements_getactivewatches.sh
. ./elements_pegin.sh
. ./elements_pegout.sh
. ./paymentalist.sh
. ./ark.sh
. ./ark_watchrequest.sh
. ./ark_callbacks.sh
. ./ark_manage_missed.sh

main() {
  trace "Entering main()..."

  local step=0
  local cmd
  local http_method
  local line
  local content_length
  local response
  local returncode

  while read line; do
    line=$(echo "${line}" | tr -d '\r\n')
    trace "[main] line=${line}"

    if [ "${cmd}" = "" ]; then
      # First line!
      # Looking for something like:
      # GET /cmd/params HTTP/1.1
      # POST / HTTP/1.1
      cmd=$(echo "${line}" | cut -d '/' -f2 | cut -d ' ' -f1)
      trace "[main] cmd=${cmd}"
      http_method=$(echo "${line}" | cut -d ' ' -f1)
      trace "[main] http_method=${http_method}"
      if [ "${http_method}" = "GET" ]; then
        step=1
      fi
    fi
    if [ "${line}" = "" ]; then
      trace "[main] empty line"
      if [ ${step} -eq 1 ]; then
        trace "[main] body part finished, disconnecting"
        break
      else
        trace "[main] headers part finished, body incoming"
        step=1
      fi
    fi
    # line=content-length: 406
    case "${line}" in *[cC][oO][nN][tT][eE][nN][tT]-[lL][eE][nN][gG][tT][hH]*)
      content_length=$(echo "${line}" | cut -d ' ' -f2)
      trace "[main] content_length=${content_length}";
      ;;
    esac
    if [ ${step} -eq 1 ]; then
      trace "[main] step=${step}"
      if [ "${http_method}" = "POST" ] && [ "${content_length}" -gt "0" ]; then
#        read -rd '' -n ${content_length} line
        line=$(dd bs=1 count=${content_length} 2>/dev/null)
        line=$(printf '%s' "${line}" | jq -c)
        trace "[main] line=${line}"
      fi
      case "${cmd}" in
        helloworld)
          # GET http://192.168.111.152:8080/helloworld
          response='{"hello":"world"}'
          returncode=0
          # response_to_client "Hello, world!" 0
          # break
          ;;
        installation_info)
          # GET http://192.168.111.152:8080/info
          if [ -f "$DB_PATH/info.json" ]; then
            response=$(cat "$DB_PATH/info.json")
          else
            response='{ "error": "missing installation data" }'
          fi
          returncode=$?
          ;;
        watch)
          # POST http://192.168.111.152:8080/watch
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","unconfirmedCallbackURL":"192.168.111.233:1111/callback0conf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf"}
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","confirmedCallbackURL":"192.168.111.233:1111/callback1conf","eventMessage":"eyJib3VuY2VfYWRkcmVzcyI6IjJNdkEzeHIzOHIxNXRRZWhGblBKMVhBdXJDUFR2ZTZOamNGIiwibmJfY29uZiI6MH0K"}
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","confirmedCallbackURL":"192.168.111.233:1111/callback1conf","eventMessage":"eyJib3VuY2VfYWRkcmVzcyI6IjJNdkEzeHIzOHIxNXRRZWhGblBKMVhBdXJDUFR2ZTZOamNGIiwibmJfY29uZiI6MH0K","label":"myLabel"}

          response=$(watchrequest "${line}")
          returncode=$?
          ;;
        unwatch)
          # curl (GET) 192.168.111.152:8080/unwatch/2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp
          # or
          # POST http://192.168.111.152:8080/unwatch
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","unconfirmedCallbackURL":"192.168.111.233:1111/callback0conf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf"}
          # or
          # BODY {"id":3124}

          # args:
          # - address: string, required
          # - unconfirmedCallbackURL: string, optional
          # - confirmedCallbackURL: string, optional
          # or
          # - id: the id returned by the watch

          local address="null"
          local unconfirmedCallbackURL="null"
          local confirmedCallbackURL="null"
          local watchid="null"

          # Let's make it work even for a GET request (equivalent to a POST with empty json object body)
          if [ "$http_method" = "POST" ]; then
            address=$(echo "${line}" | jq -r ".address")
            unconfirmedCallbackURL=$(echo "${line}" | jq -r ".unconfirmedCallbackURL")
            confirmedCallbackURL=$(echo "${line}" | jq -r ".confirmedCallbackURL")
            watchid=$(echo "${line}" | jq ".id")
          else
            address=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          fi

          response=$(unwatchrequest "${watchid}" "${address}" "${unconfirmedCallbackURL}" "${confirmedCallbackURL}")
          returncode=$?
          ;;
        watchxpub)
          # POST http://192.168.111.152:8080/watchxpub
          # BODY {"label":"4421","pub32":"tpubD6NzVbkrYhZ4YR3QK2tyfMMvBghAvqtNaNK1LTyDWcRHLcMUm3ZN2cGm5BS3MhCRCeCkXQkTXXjiJgqxpqXK7PeUSp86DTTgkLpcjMtpKWk","path":"0/n","nstart":0,"unconfirmedCallbackURL":"192.168.111.233:1111/callback0conf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf"}
          # curl -H "Content-Type: application/json" -d '{"label":"2219","pub32":"upub5GtUcgGed1aGH4HKQ3vMYrsmLXwmHhS1AeX33ZvDgZiyvkGhNTvGd2TA5Lr4v239Fzjj4ZY48t6wTtXUy2yRgapf37QHgt6KWEZ6bgsCLpb","path":"0/1/n","nstart":55,"unconfirmedCallbackURL":"192.168.111.233:1111/callback0conf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf"}' proxy:8888/watchxpub

          response=$(watchpub32request "${line}")
          returncode=$?
          ;;
        unwatchxpubbyxpub)
          # GET http://192.168.111.152:8080/unwatchxpubbyxpub/tpubD6NzVbkrYhZ4YR3QK2tyfMMvBghAvqtNaNK1LTyDWcRHLcMUm3ZN2cGm5BS3MhCRCeCkXQkTXXjiJgqxpqXK7PeUSp86DTTgkLpcjMtpKWk

          response=$(unwatchpub32request "${line}")
          returncode=$?
          ;;
        unwatchxpubbylabel)
          # GET http://192.168.111.152:8080/unwatchxpubbylabel/4421

          response=$(unwatchpub32labelrequest "${line}")
          returncode=$?
          ;;
        getactivewatchesbyxpub)
          # GET http://192.168.111.152:8080/getactivewatchesbyxpub/tpubD6NzVbkrYhZ4YR3QK2tyfMMvBghAvqtNaNK1LTyDWcRHLcMUm3ZN2cGm5BS3MhCRCeCkXQkTXXjiJgqxpqXK7PeUSp86DTTgkLpcjMtpKWk

          response=$(getactivewatchesbyxpub "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        getactivewatchesbylabel)
          # GET http://192.168.111.152:8080/getactivewatchesbylabel/4421

          response=$(getactivewatchesbylabel "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        getactivexpubwatches)
          # GET http://192.168.111.152:8080/getactivexpubwatches

          response=$(getactivexpubwatches)
          returncode=$?
          ;;
        watchtxid)
          # POST http://192.168.111.152:8080/watchtxid
          # BODY {"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","confirmedCallbackURL":"192.168.111.233:1111/callback1conf","xconfCallbackURL":"192.168.111.233:1111/callbackXconf","nbxconf":6}
          # curl -H "Content-Type: application/json" -d '{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","confirmedCallbackURL":"192.168.111.233:1111/callback1conf","xconfCallbackURL":"192.168.111.233:1111/callbackXconf","nbxconf":6}' proxy:8888/watchtxid

          response=$(watchtxidrequest "${line}")
          returncode=$?
          ;;
        unwatchtxid)
          # POST http://192.168.111.152:8080/unwatchtxid
          # BODY {"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","confirmedCallbackURL":"192.168.111.233:1111/callback1conf","xconfCallbackURL":"192.168.111.233:1111/callbackxconf"}
          # or
          # BODY {"id":3124}

          # args:
          # - txid: string, required
          # - confirmedCallbackURL: string, optional
          # - xconfCallbackURL: string, optional
          # or
          # - id: the id returned by watchtxid

          local txid=$(echo "${line}" | jq -r ".txid")
          local confirmedCallbackURL=$(echo "${line}" | jq -r ".confirmedCallbackURL")
          local xconfCallbackURL=$(echo "${line}" | jq -r ".xconfCallbackURL")
          local watchid=$(echo "${line}" | jq ".id")

          response=$(unwatchtxidrequest "${watchid}" "${txid}" "${confirmedCallbackURL}" "${xconfCallbackURL}")
          returncode=$?
          ;;
        getactivewatches)
          # curl (GET) 192.168.111.152:8080/getactivewatches

          response=$(getactivewatches)
          returncode=$?
          ;;
        get_txns_by_watchlabel)
          # curl (GET) 192.168.111.152:8080/get_txns_by_watchlabel/<label>/<count>
          response=$(get_txns_by_watchlabel "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)" "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f4)")
          returncode=$?
          ;;
        get_unused_addresses_by_watchlabel)
          # curl (GET) 192.168.111.152:8080/get_unused_addresses_by_watchlabel/<label>/<count>
          response=$(get_unused_addresses_by_watchlabel "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)" "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f4)")
          returncode=$?
          ;;
        getbestblockhash)
          # curl (GET) http://192.168.111.152:8080/getbestblockhash

          response=$(get_best_block_hash)
          returncode=$?
          ;;
        getblockhash)
          # curl (GET) http://192.168.111.152:8080/getblockhash/522322

          response=$(get_blockhash "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        getblockinfo)
          # curl (GET) http://192.168.111.152:8080/getblockinfo/000000006f82a384c208ecfa04d05beea02d420f3f398ddda5c7f900de5718ea

          response=$(get_block_info "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        getblockchaininfo)
          # http://192.168.111.152:8080/getblockchaininfo

          response=$(get_blockchain_info)
          returncode=$?
          ;;
        gettransaction)
          # curl (GET) http://192.168.111.152:8080/gettransaction/af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648

          response=$(get_rawtransaction "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        getbestblockinfo)
          # curl (GET) http://192.168.111.152:8080/getbestblockinfo

          response=$(get_best_block_info)
          returncode=$?
          ;;
        executecallbacks)
          # curl (GET) http://192.168.111.152:8080/executecallbacks

          returncode=0
          response=$(elements_manage_not_imported) || returncode=1
          response=$(elements_manage_missed_conf) || returncode=1
          response=$(elements_do_callbacks) || returncode=1
          response=$(manage_not_imported) || returncode=1
          response=$(manage_missed_conf) || returncode=1
          response=$(do_callbacks) || returncode=1
          if [ "${FEATURE_ARK}" = "true" ]; then
            response=$(ark_manage_missed periodic) || returncode=1
          fi
          ;;
        get_txns_spending)
          # curl (GET) http://192.168.111.152:8080/get_txns_spending/20/10

          response=$(get_txns_spending "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)" "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f4)")
          returncode=$?
          ;;
        getbalance)
          # curl (GET) http://192.168.111.152:8080/getbalance
          # curl (GET) http://192.168.111.152:8080/getbalance/01 (spending wallet number)

          walletname=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          if [ "${walletname}" = "getbalance" ]; then
            walletname=""
          fi

          response=$(getbalance "${walletname}")
          returncode=$?
          ;;
        getbalances)
          # curl (GET) http://192.168.111.152:8080/getbalances
          # curl (GET) http://192.168.111.152:8080/getbalances/01 (spending wallet number)

          walletname=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          if [ "${walletname}" = "getbalances" ]; then
            walletname=""
          fi

          response=$(getbalances "${walletname}")
          returncode=$?
          ;;
        getbalancebyxpub)
          # curl (GET) http://192.168.111.152:8080/getbalancebyxpub/upub5GtUcgGed1aGH4HKQ3vMYrsmLXwmHhS1AeX33ZvDgZiyvkGhNTvGd2TA5Lr4v239Fzjj4ZY48t6wTtXUy2yRgapf37QHgt6KWEZ6bgsCLpb

          response=$(getbalancebyxpub "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        getbalancebyxpublabel)
          # curl (GET) http://192.168.111.152:8080/getbalancebyxpublabel/2219

          response=$(getbalancebyxpublabel "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        listunspent)
          # All params are optional:
          #
          # curl (GET) http://192.168.111.152:8080/listunspent
          # curl (POST) http://192.168.111.152:8080/listunspent
          # BODY {"minconf":1,"maxconf":9999999,"addresses":["2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp"]}
          # BODY {"minamount":0.0001,"maxamount":0.1,"maxcount":10}
          # BODY {"minamount":0.0001,"maxamount":0.1,"maxcount":10,"wallet":"01"}

          if [ "$http_method" = "POST" ]; then
            response=$(listunspent "${line}")
          else
            response=$(listunspent "{}")
          fi

          returncode=$?
          ;;
        getnewaddress)
          # curl (GET) http://192.168.111.152:8080/getnewaddress
          # curl (GET) http://192.168.111.152:8080/getnewaddress/bech32
          #
          # or...
          # POST http://192.168.111.152:8080/getnewaddress
          # BODY {"addressType":"bech32","label":"myLabel"}
          # BODY {"label":"myLabel"}
          # BODY {"addressType":"p2sh-segwit"}
          # BODY {"addressType":"bech32","label":"myLabel","wallet":"01"}
          # BODY {"label":"myLabel","wallet":"01"}
          # BODY {"addressType":"p2sh-segwit","wallet":"01"}
          # BODY {"wallet":"01"}
          # BODY {}

          # Let's make it work even for a GET request (equivalent to a POST with empty json object body)
          if [ "$http_method" = "POST" ]; then
            address_type=$(echo "${line}" | jq -er ".addressType // empty")
            label=$(echo "${line}" | jq -er ".label // empty")
            wallet=$(echo "${line}" | jq -er ".wallet // empty")
          else
            address_type=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          fi

          response=$(getnewaddress "${address_type}" "${label}" "${wallet}")
          returncode=$?
          ;;
        validateaddress)
          # GET http://192.168.111.152:8080/validateaddress/tb1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqp3mvzv

          response=$(validateaddress "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        spend)
          # POST http://192.168.111.152:8080/spend
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","amount":0.00233,"eventMessage":"eyJ3aGF0ZXZlciI6MTIzfQo=","confTarget":6,"replaceable":true,"subtractfeefromamount":false}
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","amount":0.00233,"eventMessage":"eyJ3aGF0ZXZlciI6MTIzfQo=","confTarget":6,"replaceable":true,"subtractfeefromamount":false,"wallet":"01"}

          response=$(spend "${line}")
          returncode=$?
          ;;
        sendmany)
          # POST http://192.168.111.152:8080/sendmany
          # BODY {"amounts":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233,"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233},"confTarget":6,"replaceable":true,"subtractfeefromamount":false}
          # BODY {"amounts":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233,"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233},"replaceable":true,"subtractfeefromamount":false,"fee_rate":0.0001,"wallet":"01"}

          response=$(sendmany "${line}")
          returncode=$?
          ;;
        createrawtransaction)
          # POST http://192.168.111.152:8080/createrawtransaction
          # BODY {"inputs":[{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","vout":0}],"outputs":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233}}
          # BODY {"inputs":[{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","vout":0}],"outputs":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233},"locktime":1234,"replaceable":true,"wallet":"01"}
          # BODY {"inputs":[{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","vout":0}],"outputs":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233},"wallet":"01"}

          response=$(createrawtransaction "${line}")
          returncode=$?
          ;;
        decoderawtransaction)
          # POST http://192.168.111.152:8080/decoderawtransaction
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f"}
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f","wallet":"01"}

          response=$(decoderawtransaction "${line}")
          returncode=$?
          ;;
        fundrawtransaction)
          # POST http://192.168.111.152:8080/fundrawtransaction
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f"}
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f","wallet":"01"}
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f","options":{"changeAddress":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp"},"wallet":"01"}

          response=$(fundrawtransaction "${line}")
          returncode=$?
          ;;
        signrawtransaction)
          # POST http://192.168.111.152:8080/signrawtransaction
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f"}
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f","wallet":"01"}

          response=$(signrawtransaction "${line}")
          returncode=$?
          ;;
        sendrawtransaction)
          # POST http://192.168.111.152:8080/sendrawtransaction
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f"}
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f","maxfeerate":0.00000010,"wallet":"01"}
          # BODY {"hex":"02000000000101b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd33870000000000ffffffff01a08601000000000017a914f","wallet":"01"}

          response=$(sendrawtransaction "${line}")
          returncode=$?
          ;;
        createfundedpsbt)
          # POST http://192.168.111.152:8080/createfundedpsbt
          # BODY {"inputs":[{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","vout":0}],"outputs":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233}}
          # BODY {"inputs":[{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","vout":0}],"outputs":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233},"locktime":1234,"options":{}"replaceable":true},"wallet":"01"}
          # BODY {"inputs":[{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","vout":0}],"outputs":{"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp":0.00233},"wallet":"01"}

          response=$(createfundedpsbt "${line}")
          returncode=$?
          ;;
        processpsbt)
          # POST http://192.168.111.152:8080/processpsbt
          # BODY {"psbt":"cHNidP8BAJoCAAAAAmSFBxSzet6d9IQeX3bpQKQRStIxmaQVw5e+qLgMXU/lAAAAAAD9////SzgDmzTMTyIZlSY0OX0fskhBP9WvnWbD57FVJ6pD8gYEAAAAAP3///8C3mdnAAAAAAAWABS5Fm1aRnlsv2IK3i3id7VbDsImDICWmAIAAAAAFgAU0Gg0od2UJtwuCvuFVGP9n+3jlTcAAAAAAAEBHwAAAAIAAAAAFgAUNdLkOealkIM0ckDxRCxgzVJuo7wAAAAA"}
          # BODY {"psbt":"cHNidP8BAJ...","wallet":"01"}
          # BODY {"psbt":"cHNidP8BAJ...","wallet":"01","sign":false}
          # BODY {"psbt":"cHNidP8BAJ...","sign":false, finalize:false}

          response=$(processpsbt "${line}")
          returncode=$?
          ;;
        finalizepsbt)
          # POST http://192.168.111.152:8080/finalizepsbt
          # BODY {"psbt":"cHNidP8BAJoCAAAAAmSFBxSzet6d9IQeX3bpQKQRStIxmaQVw5e+qLgMXU/lAAAAAAD9////SzgDmzTMTyIZlSY0OX0fskhBP9WvnWbD57FVJ6pD8gYEAAAAAP3///8C3mdnAAAAAAAWABS5Fm1aRnlsv2IK3i3id7VbDsImDICWmAIAAAAAFgAU0Gg0od2UJtwuCvuFVGP9n+3jlTcAAAAAAAEBHwAAAAIAAAAAFgAUNdLkOealkIM0ckDxRCxgzVJuo7wAAAAA"}
          # BODY {"psbt":"cHNidP8BAJ...","wallet":"01"}
          # BODY {"psbt":"cHNidP8BAJ...","wallet":"01","extract":false}

          response=$(finalizepsbt "${line}")
          returncode=$?
          ;;
        decodepsbt)
          # POST http://192.168.111.152:8080/decodepsbt
          # BODY {"psbt":"cHNidP8BAJoCAAAAAmSFBxSzet6d9IQeX3bpQKQRStIxmaQVw5e+qLgMXU/lAAAAAAD9////SzgDmzTMTyIZlSY0OX0fskhBP9WvnWbD57FVJ6pD8gYEAAAAAP3///8C3mdnAAAAAAAWABS5Fm1aRnlsv2IK3i3id7VbDsImDICWmAIAAAAAFgAU0Gg0od2UJtwuCvuFVGP9n+3jlTcAAAAAAAEBHwAAAAIAAAAAFgAUNdLkOealkIM0ckDxRCxgzVJuo7wAAAAA"}

          response=$(decodepsbt "${line}")
          returncode=$?
          ;;
        testmempoolaccept)
          # POST http://192.168.111.152:8080/testmempoolaccept
          # BODY {"rawtx":"0200000000010124b5f4c2d8222647418287757bf047fdbee4c4acab7dcb7bacf85ebdc4fe101e0100000000fdffffff02001bb700000000001600146048ff3629d0d53670d0885a8ed67a52a64aaeebb85216020000000016001406ce9d65e6b513a0436f57e19d5ed8fc91c62ed4024730440220121a654484cdcec53d59a8511a95176bfbf33be4f0b1ddb16d576f163c6f7bfc02203532d6c06067575acd5aa21d115b7e8deb3be1b04c3f090c018c3fbbab17284d01210261729ae9bee845b374cd912facef17ff10ec7417b778cecc8b42ce6bd13cc77e00000000"}

          response=$(testmempoolaccept "${line}")
          returncode=$?
          ;;
        getaddressinfo)
          # POST http://192.168.111.152:8080/getaddressinfo
          # BODY {"address": "tb1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqp3mvzv", "wallet": "01"}
          # BODY {"address": "tb1p5cyxnuxmeuwuvkwfem96lqzszd02n6xdcjrs20cac6yqjjwudpxqp3mvzv"}

          response=$(getaddressinfo "${line}")
          returncode=$?
          ;;
        decodescript)
          # GET http://192.168.111.152:8080/decodescript/001450282b3679af5c7094cb33d6d9d320884a4f3270

          response=$(decodescript "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        bumpfee)
          # POST http://192.168.111.152:8080/bumpfee
          # BODY {"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648","confTarget":4}
          # BODY {"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648"}
          # BODY {"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648","confTarget":4,"wallet":"01"}
          # BODY {"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648","wallet":"01"}

          response=$(bumpfee "${line}")
          returncode=$?
          ;;
        lockunspent)
          # POST http://192.168.111.152:8080/lockunspent
          # BODY {"unlock":true,"utxos":[{"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648","vout":0}]}
          # BODY {"unlock":false,"utxos":[{"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648","vout":0}]}
          # BODY {"unlock":false,"utxos":[{"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648","vout":0}],"persistent":true}
          # BODY {"unlock":false,"utxos":[{"txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648","vout":0}],"wallet":"01"}

          response=$(lockunspent "${line}")
          returncode=$?
          ;;
        listlockunspent)
          # curl (GET) http://192.168.111.152:8080/listlockunspent
          # curl (GET) http://192.168.111.152:8080/listlockunspent/01 (spending wallet number)

          walletname=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          if [ "${walletname}" = "listlockunspent" ]; then
            walletname=""
          fi

          response=$(listlockunspent "${walletname}")
          returncode=$?
          ;;
        createbatcher)
          # POST http://192.168.111.152:8080/createbatcher
          #
          # args:
          # - batcherLabel, optional, id can be used to reference the batcher
          # - confTarget, optional, overriden by batchspend's confTarget, default Bitcoin Core conf_target will be used if not supplied
          # NOTYET - feeRate, sat/vB, optional, overrides confTarget if supplied, overriden by batchspend's feeRate, default Bitcoin Core fee policy will be used if not supplied
          #
          # response:
          # - batcherId, the batcher id
          #
          # BODY {"batcherLabel":"lowfees","confTarget":32}
          # NOTYET BODY {"batcherLabel":"highfees","feeRate":231.8}

          response=$(createbatcher "${line}")
          returncode=$?
          ;;
        updatebatcher)
          # POST http://192.168.111.152:8080/updatebatcher
          #
          # args:
          # - batcherId, optional, batcher id to update, will update default batcher if not supplied
          # - batcherLabel, optional, id can be used to reference the batcher, will update default batcher if not supplied, if id is present then change the label with supplied text
          # - confTarget, optional, new confirmation target for the batcher
          # NOTYET - feeRate, sat/vB, optional, new feerate for the batcher
          #
          # response:
          # - batcherId, the batcher id
          # - batcherLabel, the batcher label
          # - confTarget, the batcher default confirmation target
          # NOTYET - feeRate, the batcher default feerate
          #
          # BODY {"batcherId":5,"confTarget":12}
          # NOTYET BODY {"batcherLabel":"highfees","feeRate":400}
          # NOTYET BODY {"batcherId":3,"label":"ultrahighfees","feeRate":800}
          # BODY {"batcherLabel":"fast","confTarget":2}

          response=$(updatebatcher "${line}")
          returncode=$?
          ;;
        addtobatch)
          # POST http://192.168.111.152:8080/addtobatch
          #
          # args:
          # - address, required, desination address
          # - amount, required, amount to send to the destination address
          # - outputLabel, optional, if you want to reference this output
          # - batcherId, optional, the id of the batcher to which the output will be added, default batcher if not supplied, overrides batcherLabel
          # - batcherLabel, optional, the label of the batcher to which the output will be added, default batcher if not supplied
          # - webhookUrl, optional, the webhook to call when the batch is broadcast
          #
          # response:
          # - batcherId, the id of the batcher
          # - outputId, the id of the added output
          # - nbOutputs, the number of outputs currently in the batch
          # - oldest, the timestamp of the oldest output in the batch
          # - total, the current sum of the batch's output amounts
          #
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","amount":0.00233}
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","amount":0.00233,"batcherId":34,"webhookUrl":"https://myCypherApp:3000/batchExecuted"}
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","amount":0.00233,"batcherLabel":"lowfees","webhookUrl":"https://myCypherApp:3000/batchExecuted"}
          # BODY {"address":"2N8DcqzfkYi8CkYzvNNS5amoq3SbAcQNXKp","amount":0.00233,"batcherId":34,"webhookUrl":"https://myCypherApp:3000/batchExecuted"}

          response=$(addtobatch "${line}")
          returncode=$?
          ;;
        removefrombatch)
          # POST http://192.168.111.152:8080/removefrombatch
          #
          # args:
          # - outputId, required, id of the output to remove
          #
          # response:
          # - batcherId, the id of the batcher
          # - outputId, the id of the removed output if found
          # - nbOutputs, the number of outputs currently in the batch
          # - oldest, the timestamp of the oldest output in the batch
          # - total, the current sum of the batch's output amounts
          #
          # BODY {"outputId":72}

          response=$(removefrombatch "${line}")
          returncode=$?
          ;;
        batchspend)
          # POST http://192.168.111.152:8080/batchspend
          #
          # args:
          # - batcherId, optional, id of the batcher to execute, overrides batcherLabel, default batcher will be spent if not supplied
          # - batcherLabel, optional, label of the batcher to execute, default batcher will be executed if not supplied
          # - confTarget, optional, overrides default value of createbatcher, default to value of createbatcher, default Bitcoin Core conf_target will be used if not supplied
          # NOTYET - feeRate, optional, overrides confTarget if supplied, overrides default value of createbatcher, default to value of createbatcher, default Bitcoin Core value will be used if not supplied
          #
          # response:
          # - batcherId, id of the executed batcher
          # - confTarget, conf_target used for the spend
          # - nbOutputs, the number of outputs spent in the batch
          # - oldest, the timestamp of the oldest output in the spent batch
          # - total, the sum of the spent batch's output amounts
          # - txid, the batch transaction id
          # - hash, the transaction hash
          # - tx details: firstseen, size, vsize, replaceable, fee
          # - outputs
          #
          # {"result":{
          #    "batcherId":34,
          #    "confTarget":6,
          #    "nbOutputs":83,
          #    "oldest":123123,
          #    "total":10.86990143,
          #    "txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648",
          #    "hash":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648",
          #    "details":{
          #      "firstseen":123123,
          #      "size":424,
          #      "vsize":371,
          #      "replaceable":yes,
          #      "fee":0.00004112
          #    },
          #    "outputs":{
          #      "1abc":0.12,
          #      "3abc":0.66,
          #      "bc1abc":2.848,
          #      ...
          #    }
          #  }
          # },"error":null}
          #
          # BODY {}
          # BODY {"batcherId":34,"confTarget":12}
          # NOTYET BODY {"batcherLabel":"highfees","feeRate":233.7}
          # BODY {"batcherId":411,"confTarget":6}

          response=$(batchspend "${line}")
          returncode=$?
          ;;
        getbatcher)
          # POST (GET) http://192.168.111.152:8080/getbatcher
          #
          # args:
          # - batcherId, optional, id of the batcher, overrides batcherLabel, default batcher will be used if not supplied
          # - batcherLabel, optional, label of the batcher, default batcher will be used if not supplied
          #
          # response:
          # {"result":{"batcherId":1,"batcherLabel":"default","confTarget":6,"nbOutputs":12,"oldest":123123,"total":0.86990143},"error":null}
          #
          # BODY {}
          # BODY {"batcherId":34}

          if [ "$http_method" = "GET" ]; then
            line='{}'
          fi

          response=$(getbatcher "${line}")
          returncode=$?
          ;;
        getbatchdetails)
          # POST (GET) http://192.168.111.152:8080/getbatchdetails
          #
          # args:
          # - batcherId, optional, id of the batcher, overrides batcherLabel, default batcher will be used if not supplied
          # - batcherLabel, optional, label of the batcher, default batcher will be used if not supplied
          # - txid, optional, if you want the details of an executed batch, supply the batch txid, will return current pending batch
          #     if not supplied
          #
          # response:
          # {"result":{
          #    "batcherId":34,
          #    "batcherLabel":"Special batcher for a special client",
          #    "confTarget":6,
          #    "nbOutputs":83,
          #    "oldest":123123,
          #    "total":10.86990143,
          #    "txid":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648",
          #    "hash":"af867c86000da76df7ddb1054b273ca9e034e8c89d049b5b2795f9f590f67648",
          #    "details":{
          #      "firstseen":123123,
          #      "size":424,
          #      "vsize":371,
          #      "replaceable":yes,
          #      "fee":0.00004112
          #    },
          #    "outputs":[
          #      "1abc":0.12,
          #      "3abc":0.66,
          #      "bc1abc":2.848,
          #      ...
          #    ]
          #  }
          # },"error":null}
          #
          # BODY {}
          # BODY {"batcherId":34}

          response=$(getbatchdetails "${line}")
          returncode=$?
          ;;
        listbatchers)
          # curl (GET) http://192.168.111.152:8080/listbatchers
          #
          # response:
          # {"result":[
          #   {"batcherId":1,"batcherLabel":"default","confTarget":6,"nbOutputs":12,"oldest":123123,"total":0.86990143},
          #   {"batcherId":2,"batcherLabel":"lowfee","confTarget":32,"nbOutputs":44,"oldest":123123,"total":0.49827387},
          #   {"batcherId":3,"batcherLabel":"highfee","confTarget":2,"nbOutputs":7,"oldest":123123,"total":4.16843782}
          #  ],
          #  "error":null}

          response=$(listbatchers)
          returncode=$?
          ;;
        bitcoin_estimatesmartfee)
          # POST http://192.168.111.152:8080/bitcoin_estimatesmartfee
          # BODY {"confTarget":2}

          response=$(bitcoin_estimatesmartfee "$(echo "${line}" | jq -r ".confTarget")")
          returncode=$?
          ;;
        bitcoin_generatetoaddress)
          # GET with no parameters ==> http://192.168.111.152:8080/bitcoin_generatetoaddress
          # POST http://192.168.111.152:8080/bitcoin_generatetoaddress
          # BODY {"nbblocks":1, "address":"hex", "maxtries":123}

          if [ "$http_method" = "POST" ]; then
            response=$(bitcoin_generatetoaddress "${line}")
          else
            response=$(bitcoin_generatetoaddress "{}")
          fi
          returncode=$?
          ;;
        bitcoin_gettxoutproof)
          # POST http://192.168.111.152:8080/bitcoin_gettxoutproof
          # BODY
          # {
	        #   "txids": "[\"3bdb32c04e10b6c399bd3657ef8b0300649189e90d7cb79c4f997dea8fb532cb\",\"....\"]",
	        #   "blockhash": "0000000000000000007962066dcd6675830883516bcf40047d42740a85eb2919"
          # }
          response=$(bitcoin_gettxoutproof "$(echo "${line}" | jq -r ".txids")" "$(echo ${line} | jq -r ".blockhash // empty")")
          returncode=$?
          ;;
        bitcoin_getfeerate)
          # POST http://192.168.111.152:8080/bitcoin_getfeerate
          # BODY {"confTarget":4}
          #
          # args:
          # - confTarget the required confirmation target in blocks
          #
          # response:
          # - feerate, the feerate in sat/vB
          #
          # BODY {"feerate":20.4}

          local conf_target=$(echo "${line}" | jq -er ".confTarget // empty")
          response=$(getfeerate "${conf_target}")
          returncode=$?
          ;;
        deriveindex)
          # curl GET http://192.168.111.152:8080/deriveindex/25-30
          # curl GET http://192.168.111.152:8080/deriveindex/34

          response=$(deriveindex "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        derivepubpath)
          # POST http://192.168.111.152:8080/derivepubpath
          # BODY {"pub32":"tpubD6NzVbkrYhZ4YR3QK2tyfMMvBghAvqtNaNK1LTyDWcRHLcMUm3ZN2cGm5BS3MhCRCeCkXQkTXXjiJgqxpqXK7PeUSp86DTTgkLpcjMtpKWk","path":"0/25-30"}
          # BODY {"pub32":"upub5GtUcgGed1aGH4HKQ3vMYrsmLXwmHhS1AeX33ZvDgZiyvkGhNTvGd2TA5Lr4v239Fzjj4ZY48t6wTtXUy2yRgapf37QHgt6KWEZ6bgsCLpb","path":"0/25-30"}
          # BODY {"pub32":"vpub5SLqN2bLY4WeZF3kL4VqiWF1itbf3A6oRrq9aPf16AZMVWYCuN9TxpAZwCzVgW94TNzZPNc9XAHD4As6pdnExBtCDGYRmNJrcJ4eV9hNqcv","path":"0/25-30"}

          response=$(derivepubpath "${line}")
          returncode=$?
          ;;
        deriveindex_bitcoind)
          # curl GET http://192.168.111.152:8080/deriveindex_bitcoind/25-30
          # curl GET http://192.168.111.152:8080/deriveindex_bitcoind/34

          response=$(deriveindex_bitcoind "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        derivepubpath_bitcoind)
          # POST http://192.168.111.152:8080/derivepubpath_bitcoind
          # BODY {"pub32":"tpubD6NzVbkrYhZ4YR3QK2tyfMMvBghAvqtNaNK1LTyDWcRHLcMUm3ZN2cGm5BS3MhCRCeCkXQkTXXjiJgqxpqXK7PeUSp86DTTgkLpcjMtpKWk","path":"0/25-30"}
          # BODY {"pub32":"upub5GtUcgGed1aGH4HKQ3vMYrsmLXwmHhS1AeX33ZvDgZiyvkGhNTvGd2TA5Lr4v239Fzjj4ZY48t6wTtXUy2yRgapf37QHgt6KWEZ6bgsCLpb","path":"0/25-30"}
          # BODY {"pub32":"vpub5SLqN2bLY4WeZF3kL4VqiWF1itbf3A6oRrq9aPf16AZMVWYCuN9TxpAZwCzVgW94TNzZPNc9XAHD4As6pdnExBtCDGYRmNJrcJ4eV9hNqcv","path":"0/25-30"}

          response=$(derivepubpath_bitcoind "${line}")
          returncode=$?
          ;;
        getmempoolinfo)
          # curl GET http://192.168.111.152:8080/getmempoolinfo

          response=$(get_mempool_info)
          returncode=$?
          ;;
        ln_getinfo)
          # GET http://192.168.111.152:8080/ln_getinfo

          response=$(ln_getinfo)
          returncode=$?
          ;;
        ln_getconnectionstring)
          # GET http://192.168.111.152:8080/ln_getconnectionstring

          response=$(ln_get_connection_string)
          returncode=$?
          ;;
        ln_create_invoice)
          # POST http://192.168.111.152:8080/ln_create_invoice
          # BODY {"msatoshi":"10000","label":"koNCcrSvhX3dmyFhW","description":"Bylls order #10649","expiry":"900","callback_url":"http://192.168.122.159"}

          response=$(ln_create_invoice "${line}")
          returncode=$?
          ;;
        ln_pay)
          # POST http://192.168.111.152:8080/ln_pay
          # BODY {"bolt11":"lntb1pdca82tpp5gv8mn5jqlj6xztpnt4r472zcyrwf3y2c3cvm4uzg2gqcnj90f83qdp2gf5hgcm0d9hzqnm4w3kx2apqdaexgetjyq3nwvpcxgcqp2g3d86wwdfvyxcz7kce7d3n26d2rw3wf5tzpm2m5fl2z3mm8msa3xk8nv2y32gmzlhwjved980mcmkgq83u9wafq9n4w28amnmwzujgqpmapcr3","expected_msatoshi":"10000","expected_description":"Bitcoin Outlet order #7082"}

          response=$(ln_pay "${line}")
          returncode=$?
          ;;
        ln_listpays)
          # GET http://192.168.111.152:8080/ln_listpays
          # POST http://192.168.111.152:8080/ln_listpays
          # BODY {"bolt11":"lntb1pdca82tpp5gv8mn5jqlj6xztpnt4r472zcyrwf3y2c3cvm4uzg2gqcnj90f83qdp2gf5hgcm0d9hzqnm4w3kx2apqdaexgetjyq3nwvpcxgcqp2g3d86wwdfvyxcz7kce7d3n26d2rw3wf5tzpm2m5fl2z3mm8msa3xk8nv2y32gmzlhwjved980mcmkgq83u9wafq9n4w28amnmwzujgqpmapcr3"}
          # BODY {"index":"updated","start":12345,"limit":100}
          # Unfiltered requests require index and limit (1-100); start defaults to 0.
          if [ "$http_method" = "POST" ] && ! printf '%s' "${line}" | jq -e 'all(.index, .start, .limit; . != "")' >/dev/null 2>&1; then
            response='{"code":-32602,"message":"Empty pagination parameter"}'
            returncode=1
          elif [ "$http_method" = "POST" ]; then
            response=$(ln_listpays \
              "$(printf '%s' "${line}" | jq -r '.bolt11 // empty')" \
              "$(printf '%s' "${line}" | jq -r '.payment_hash // empty')" \
              "$(printf '%s' "${line}" | jq -r '.status // empty')" \
              "$(printf '%s' "${line}" | jq -r '.index | select(. != null)')" \
              "$(printf '%s' "${line}" | jq -r '.start | select(. != null)')" \
              "$(printf '%s' "${line}" | jq -r '.limit | select(. != null)')")
            returncode=$?
          else
            response=$(ln_listpays)
            returncode=$?
          fi
          ;;
        ln_paystatus)
          # GET http://192.168.111.152:8080/ln_paystatus
          # POST http://192.168.111.152:8080/ln_paystatus
          # BODY {"bolt11":"lntb1pdca82tpp5gv8mn5jqlj6xztpnt4r472zcyrwf3y2c3cvm4uzg2gqcnj90f83qdp2gf5hgcm0d9hzqnm4w3kx2apqdaexgetjyq3nwvpcxgcqp2g3d86wwdfvyxcz7kce7d3n26d2rw3wf5tzpm2m5fl2z3mm8msa3xk8nv2y32gmzlhwjved980mcmkgq83u9wafq9n4w28amnmwzujgqpmapcr3"}
          # BODY {}

          # Let's make it work even for a GET request (equivalent to a POST with empty json object body)
          if [ "$http_method" = "POST" ]; then
            bolt11=$(echo "${line}" | jq -r ".bolt11 // empty")
          else
            bolt11=
          fi

          response=$(ln_paystatus "${bolt11}")
          returncode=$?
          ;;
        ln_newaddr)
          # GET http://192.168.111.152:8080/ln_newaddr

          response=$(ln_newaddr)
          returncode=$?
          ;;
        ln_connectfund)
          # POST http://192.168.111.152:8080/ln_connectfund
          # BODY {"peer":"nodeId@ip:port","msatoshi":"100000","callbackUrl":"https://callbackUrl/?channelReady=f3y2c3cvm4uzg2gq"}
          # curl -H "Content-Type: application/json" -d '{"peer":"nodeId@ip:port","msatoshi":"100000","callbackUrl":"https://callbackUrl/?channelReady=f3y2c3cvm4uzg2gq"}' proxy:8888/ln_connectfund

          response=$(ln_connectfund "${line}")
          returncode=$?
          ;;
        ln_getinvoice)
          # GET http://192.168.111.152:8080/ln_getinvoice/label
          # GET http://192.168.111.152:8080/ln_getinvoice/koNCcrSvhX3dmyFhW

          response=$(ln_getinvoice "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        ln_delinvoice)
          # GET http://192.168.111.152:8080/ln_delinvoice/label
          # GET http://192.168.111.152:8080/ln_delinvoice/koNCcrSvhX3dmyFhW

          response=$(ln_delinvoice "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        ln_decodebolt11)
          # GET http://192.168.111.152:8080/ln_decodebolt11/bolt11
          # GET http://192.168.111.152:8080/ln_decodebolt11/lntb1pdca82tpp5gv8mn5jqlj6xztpnt4r472zcyrwf3y2c3cvm4uzg2gqcnj90f83qdp2gf5hgcm0d9hzqnm4w3kx2apqdaexgetjyq3nwvpcxgcqp2g3d86wwdfvyxcz7kce7d3n26d2rw3wf5tzpm2m5fl2z3mm8msa3xk8nv2y32gmzlhwjved980mcmkgq83u9wafq9n4w28amnmwzujgqpmapcr3

          response=$(ln_decodebolt11 "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        ln_listpeers)
          # GET http://192.168.111.152:8080/ln_listpeers

          response=$(ln_listpeers)
          returncode=$?
          ;;
        ln_listfunds)
          # GET http://192.168.111.152:8080/ln_listfunds
          response=$(ln_listfunds)
          returncode=$?
          ;;
        ln_getroute)
          # GET http://192.168.111.152:8080/ln_getroute/<node_id>/<msatoshi>/<riskfactor>
          response=$(ln_getroute "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)" "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f4)" "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f5)")
          returncode=$?
          ;;
        ln_withdraw)
          # POST http://192.168.111.152:8080/ln_withdraw
          # BODY {"destination":"segwitAddress","satoshi":"100000","feerate":0,all: false}
          response=$(ln_withdraw "${line}")
          returncode=$?
          ;;
        ots_stamp)
          # POST http://192.168.111.152:8080/ots_stamp
          # BODY {"hash":"1ddfb769eb0b8876bc570e25580e6a53afcf973362ee1ee4b54a807da2e5eed7","callbackUrl":"192.168.111.233:1111/callbackUrl"}

          # curl -v -d "{\"hash\":\"a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8\"}" localhost:8888/ots_stamp

          response=$(serve_ots_stamp "${line}")
          returncode=$?
          ;;
        ots_backoffice)
          # curl (GET) http://192.168.111.152:8080/ots_upgradeandcallback

          response=$(serve_ots_backoffice)
          returncode=$?
          ;;
        ots_getfile)
          # curl (GET) http://192.168.111.152:8080/ots_getfile/1ddfb769eb0b8876bc570e25580e6a53afcf973362ee1ee4b54a807da2e5eed7

          serve_ots_getfile "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)"
          break
          ;;
        ots_verify)
          # POST http://192.168.111.152:8080/ots_verify
          # BODY {"hash":"1ddfb769eb0b8876bc570e25580e6a53afcf973362ee1ee4b54a807da2e5eed7"}
          # BODY {"hash":"1ddfb769eb0b8876bc570e25580e6a53afcf973362ee1ee4b54a807da2e5eed7","base64otsfile":"AE9wZW5UaW1lc3RhbXBzAABQcm9vZ...gABYiWDXPXGQEDxNch"}

          # curl -v -d "{\"hash\":\"a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8\"}" localhost:8888/ots_verify
          # curl -v -d "{\"hash\":\"a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8\",\"base64otsfile\":\"$(cat a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8.ots | base64 | tr -d '\n')\"}" localhost:8888/ots_verify

          response=$(serve_ots_verify "${line}")
          returncode=$?
          ;;
        ots_info)
          # POST http://192.168.111.152:8080/ots_info
          # BODY {"hash":"1ddfb769eb0b8876bc570e25580e6a53afcf973362ee1ee4b54a807da2e5eed7"}
          # BODY {"base64otsfile":"AE9wZW5UaW1lc3RhbXBzAABQcm9vZ...gABYiWDXPXGQEDxNch"}
          # BODY {"hash":"1ddfb769eb0b8876bc570e25580e6a53afcf973362ee1ee4b54a807da2e5eed7","base64otsfile":"AE9wZW5UaW1lc3RhbXBzAABQcm9vZ...gABYiWDXPXGQEDxNch"}

          # curl -v -d "{\"hash\":\"a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8\"}" localhost:8888/ots_info
          # curl -v -d "{\"base64otsfile\":\"$(cat a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8.ots | base64 | tr -d '\n')\"}" localhost:8888/ots_info
          # curl -v -d "{\"hash\":\"a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8\",\"base64otsfile\":\"$(cat a6ea81a46fec3d02d40815b8667b388351edecedc1cc9f97aab55b566db7aac8.ots | base64 | tr -d '\n')\"}" localhost:8888/ots_info

          response=$(serve_ots_info "${line}")
          returncode=$?
          ;;
        elements_get_txns_spending)
          # curl (GET) http://192.168.111.152:8080/elements_get_txns_spending/20/10

          response=$(elements_get_txns_spending "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)" "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f4)")
          returncode=$?
          ;;
        elements_getnewaddress)
          # curl (GET) http://192.168.111.152:8080/elements_getnewaddress
          # curl (GET) http://192.168.111.152:8080/elements_getnewaddress/bech32
          #
          # or...
          # POST http://192.168.111.152:8080/elements_getnewaddress
          # BODY {"addressType":"bech32","label":"myLabel"}
          # BODY {"label":"myLabel"}
          # BODY {"addressType":"p2sh-segwit"}
          # BODY {"wallet": "02"}
          # BODY {}

          # Let's make it work even for a GET request (equivalent to a POST with empty json object body)
          if [ "$http_method" = "POST" ]; then
            address_type=$(echo "${line}" | jq -er ".addressType // empty")
            label=$(echo "${line}" | jq -er ".label // empty")
            wallet=$(echo "${line}" | jq -er ".wallet // empty")
          else
            address_type=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          fi

          response=$(elements_getnewaddress "${address_type}" "${label}" "${wallet}")
          returncode=$?
          ;;
        elements_spend)
          # POST http://192.168.111.152:8080/elements_spend
          # BODY {"address":"AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9","amount":0.00233,"assetId":"bc5ac68d102a16069c68de127773473eee0a6bc760689ce76024a3cfbfec31cf","eventMessage":"eyJ3aGF0ZXZlciI6MTIzfQo="}
          # BODY {"address":"AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9","amount":0.00233,"assetId":"bc5ac68d102a16069c68de127773473eee0a6bc760689ce76024a3cfbfec31cf","eventMessage":"eyJ3aGF0ZXZlciI6MTIzfQo=","wallet":"01"}

          response=$(elements_spend "${line}")
          returncode=$?
          ;;
        elements_getwalletinfo)
          # curl (GET) 192.168.111.152:8080/elements_getwalletinfo

          response=$(elements_getwalletinfo)
          returncode=$?
          ;;
        elements_validateaddress)
          # GET http://192.168.111.152:8080/elements_validateaddress/AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9

          response=$(elements_validateaddress "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        elements_watch)
          # POST http://192.168.111.152:8080/elements_watch
          # BODY {"address":"AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9","assetId":"bc5ac68d102a16069c68de127773473eee0a6bc760689ce76024a3cfbfec31cf","unconfirmedCallbackURL":"192.168.111.233:1111/callback0conf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf"}
          # BODY {"address":"AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9","assetId":"bc5ac68d102a16069c68de127773473eee0a6bc760689ce76024a3cfbfec31cf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf","eventMessage":"eyJib3VuY2VBZGRyZXNzIjoiQXpwcjNXSDduWDJwM1E2dkdrMzR3dUNweUZpZnB4dlRDeFRSUGdaUFlmQm5qVzVOSjZEUDJvZEtiYWVIQmRSQ0N5WU1XM1h0dmVjaUxTcGUiLCJuYkNvbmYiOjB9Cg=="}
          # eventMessage={"bounceAddress":"Azpr3WH7nX2p3Q6vGk34wuCpyFifpxvTCxTRPgZPYfBnjW5NJ6DP2odKbaeHBdRCCyYMW3XtveciLSpe","nbConf":0}
          # BODY {"address":"AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9","assetId":"bc5ac68d102a16069c68de127773473eee0a6bc760689ce76024a3cfbfec31cf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf","eventMessage":"eyJib3VuY2VBZGRyZXNzIjoiQXpwcjNXSDduWDJwM1E2dkdrMzR3dUNweUZpZnB4dlRDeFRSUGdaUFlmQm5qVzVOSjZEUDJvZEtiYWVIQmRSQ0N5WU1XM1h0dmVjaUxTcGUiLCJuYkNvbmYiOjB9Cg==","label":"myLabel"}
          response=$(elements_watchrequest "${line}")
          returncode=$?
          ;;
        elements_unwatch)
          # curl (GET) 192.168.111.152:8080/elements_unwatch/AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9
          # or
          # POST http://192.168.111.152:8080/elements_unwatch
          # BODY {"address":"AzpmavTHCTfJhUqoS28kg3aTmCzu9uqCdfkqmpCALetAoa3ERpZnHvhNzjMP3wo4XitKEMm62mjFk7B9","unconfirmedCallbackURL":"192.168.111.233:1111/callback0conf","confirmedCallbackURL":"192.168.111.233:1111/callback1conf"}
          # or
          # BODY {"id":3124}
          # args:
          # - address: string, required
          # - unconfirmedCallbackURL: string, optional
          # - confirmedCallbackURL: string, optional
          # or
          # - id: the id returned by the watch
          local address="null"
          local unconfirmedCallbackURL="null"
          local confirmedCallbackURL="null"
          local watchid="null"

          # Let's make it work even for a GET request (equivalent to a POST with empty json object body)
          if [ "$http_method" = "POST" ]; then
            address=$(echo "${line}" | jq -r ".address")
            unconfirmedCallbackURL=$(echo "${line}" | jq -r ".unconfirmedCallbackURL")
            confirmedCallbackURL=$(echo "${line}" | jq -r ".confirmedCallbackURL")
            watchid=$(echo "${line}" | jq ".id")
          else
            address=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          fi

          response=$(elements_unwatchrequest "${watchid}" "${address}" "${unconfirmedCallbackURL}" "${confirmedCallbackURL}")
          returncode=$?
          ;;
        elements_conf)
          # curl (GET) 192.168.111.152:8080/elements_conf/59e23a15fad777453819702ca432e7c01096c18314ccba90cf3436541f7f1f1a

          response=$(elements_confirmation_request "${line}")
          returncode=$?
          ;;
        elements_newblock)
          # curl (GET) 192.168.111.152:8080/elements_newblock/c7168456b69248e166a0a39ed61dbb19623de0d65789a20d5b39bc6b4371dfbb

          response=$(elements_newblock "${line}")
          returncode=$?
          ;;
        elements_getbalance)
          # curl (GET) http://192.168.111.152:8080/elements_getbalance
          # curl (GET) http://192.168.111.152:8080/elements_getbalance/01 (spending wallet number)

          wallet=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          if [ "${wallet}" = "getbalance" ]; then
            wallet=""
          fi

          response=$(elements_getbalance "${wallet}")
          returncode=$?
          ;;
        elements_gettransaction)
          # curl (GET) http://192.168.111.152:8080/elements_gettransaction/7a45ba9de1f6fbd17e123762cd5b27f18a02a72d581d019abf1030e6a5677178

          response=$(elements_get_rawtransaction $(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3))
          returncode=$?
          ;;
        elements_getbestblockhash)
          # curl (GET) http://192.168.111.152:8080/elements_getbestblockhash

          response=$(elements_get_best_block_hash)
          returncode=$?
          ;;
        elements_getblockchaininfo)
          # http://192.168.111.152:8080/elements_getblockchaininfo

          response=$(elements_get_blockchain_info)
          returncode=$?
          ;;
        elements_generatetoaddress)
          # GET with no parameters ==> http://192.168.111.152:8080/elements_generatetoaddress
          # POST http://192.168.111.152:8080/elements_generatetoaddress
          # BODY {"nbblocks":1, "address":"hex", "maxtries":123}

          if [ "$http_method" = "POST" ]; then
            response=$(elements_generatetoaddress "${line}")
          else
            response=$(elements_generatetoaddress "{}")
          fi
          returncode=$?
          ;;
        elements_gettxoutproof)
          # POST http://192.168.111.152:8080/elements_gettxoutproof
          # BODY
          # {
	        #   "txids": "[\"3bdb32c04e10b6c399bd3657ef8b0300649189e90d7cb79c4f997dea8fb532cb\",\"....\"]",
	        #   "blockhash": "0000000000000000007962066dcd6675830883516bcf40047d42740a85eb2919"
          # }
          response=$(elements_gettxoutproof "$(echo "${line}" | jq -r ".txids")" "$(echo ${line} | jq -r ".blockhash // empty")")
          returncode=$?
          ;;
        elements_deriveindex)
          # curl GET http://192.168.111.152:8080/elements_deriveindex/25-30
          # curl GET http://192.168.111.152:8080/elements_deriveindex/34

          response=$(elements_deriveindex "$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
          returncode=$?
          ;;
        elements_derivepubpath)
          # POST http://192.168.111.152:8080/elements_derivepubpath
          # BODY {"pub32":"tpubD6NzVbkrYhZ4YR3QK2tyfMMvBghAvqtNaNK1LTyDWcRHLcMUm3ZN2cGm5BS3MhCRCeCkXQkTXXjiJgqxpqXK7PeUSp86DTTgkLpcjMtpKWk","path":"0/25-30"}
          # BODY {"pub32":"upub5GtUcgGed1aGH4HKQ3vMYrsmLXwmHhS1AeX33ZvDgZiyvkGhNTvGd2TA5Lr4v239Fzjj4ZY48t6wTtXUy2yRgapf37QHgt6KWEZ6bgsCLpb","path":"0/25-30"}
          # BODY {"pub32":"vpub5SLqN2bLY4WeZF3kL4VqiWF1itbf3A6oRrq9aPf16AZMVWYCuN9TxpAZwCzVgW94TNzZPNc9XAHD4As6pdnExBtCDGYRmNJrcJ4eV9hNqcv","path":"0/25-30"}

          response=$(elements_derivepubpath "${line}")
          returncode=$?
          ;;
        elements_getmempoolinfo)
          # curl GET http://192.168.111.152:8080/elements_getmempoolinfo

          response=$(elements_get_mempool_info)
          returncode=$?
          ;;
        elements_getpeginaddress)
          # curl GET http://192.168.111.152:8080/elements_getpeginaddress
          # curl GET http://192.168.111.152:8080/elements_getpeginaddress/01

          wallet=$(echo "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)
          if [ "${wallet}" = "getbalance" ]; then
            wallet=""
          fi
          response=$(elements_getpeginaddress "${wallet}")
          returncode=$?
          ;;
        elements_claimpegin)
          # curl POST http://192.168.111.152:8080/elements_claimpegin
          # BODY {"rawtx": "020000000...", "proof": "0080da266ad8...","claim_script":"0014857769bab984f1070e038930f8a6e2142d809f71"}
          # BODY {"rawtx": "020000000...", "proof": "0080da266ad8...","claim_script":"0014857769bab984f1070e038930f8a6e2142d809f71", "wallet":"04"}

          response=$(elements_claimpegin "${line}")
          returncode=$?
          ;;
        elements_sendtomainchain)
          # curl POST http://192.168.111.152:8080/elements_sendtomainchain
          # BODY {"address":"bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq","amount":0.001,"subtractfeefromamount":true,"wallet":"04"}

          response=$(elements_sendtomainchain "${line}")
          returncode=$?
          ;;
        elements_watchtxid)
          # POST http://192.168.111.152:8080/elements_watchtxid
          # BODY {"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","confirmedCallbackURL":"http://192.168.111.233:1111/callback1conf","xconfCallbackURL":"http://192.168.111.233:1111/callbackXconf","nbxconf":6}
          # curl -H "Content-Type: application/json" -d '{"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","confirmedCallbackURL":"http://192.168.111.233:1111/callback1conf","xconfCallbackURL":"http://192.168.111.233:1111/callbackXconf","nbxconf":6}' proxy:8888/elements_watchtxid

          response=$(elements_watchtxidrequest "${line}")
          returncode=$?
          ;;
        elements_unwatchtxid)
          # POST http://192.168.111.152:8080/elements_unwatchtxid
          # BODY {"txid":"b081ca7724386f549cf0c16f71db6affeb52ff7a0d9b606fb2e5c43faffd3387","confirmedCallbackURL":"http://192.168.111.233:1111/callback1conf","xconfCallbackURL":"http://192.168.111.233:1111/callbackxconf"}
          # or
          # BODY {"id":3124}

          # args:
          # - txid: string, required
          # - confirmedCallbackURL: string, optional
          # - xconfCallbackURL: string, optional
          # or
          # - id: the id returned by watchtxid

          local txid=$(echo "${line}" | jq -r ".txid")
          local confirmedCallbackURL=$(echo "${line}" | jq -r ".confirmedCallbackURL")
          local xconfCallbackURL=$(echo "${line}" | jq -r ".xconfCallbackURL")
          local watchid=$(echo "${line}" | jq ".id")

          response=$(elements_unwatchtxidrequest "${watchid}" "${txid}" "${confirmedCallbackURL}" "${xconfCallbackURL}")
          returncode=$?
          ;;
        check_bolt11_mrh)
          # POST http://192.168.111.152:8080/check_bolt11_mrh
          # BODY {"bolt11":"lntb1pdca82tpp5gv8mn5jqlj6xztpnt4r472zcyrwf3y2c3cvm4uzg2gqcnj90f83qdp2gf5hgcm0d9hzqnm4w3kx2apqdaexgetjyq3nwvpcxgcqp2g3d86wwdfvyxcz7kce7d3n26d2rw3wf5tzpm2m5fl2z3mm8msa3xk8nv2y32gmzlhwjved980mcmkgq83u9wafq9n4w28amnmwzujgqpmapcr3"}
          # BODY {"bolt11":"lntb1pdca82tpp5g...", "network":"testnet"}
          # BODY {"bolt11":"lntb1pdca82tpp5g...", "network":"bitcoin"}
          
          local j=$(echo "${line}" | jq -r)
          trace "[check_bolt11_mrh] jq: ${j}"
          local bolt11=$(echo "${line}" | jq -r ".bolt11")
          trace "[check_bolt11_mrh] bolt11: ${bolt11}"
          local network=$(echo "${line}" | jq -r ".network // \"bitcoin\"")
          trace "[check_bolt11_mrh] network: ${network}"

          response=$(check_bolt11_mrh "${bolt11}" "${network}")
          returncode=$?
          ;;
        ark_*)
          if [ "${FEATURE_ARK}" != "true" ]; then
            response='{"error":{"code":-32601,"message":"Ark feature is not enabled"}}'
            returncode=1
          else
            case "${cmd}" in
              ark_getinfo)
                response=$(ark_getinfo)
                returncode=$?
                ;;
              ark_getbalance)
                response=$(ark_getbalance)
                returncode=$?
                ;;
              ark_listvtxos)
                response=$(ark_listvtxos)
                returncode=$?
                ;;
              ark_listmovements)
                if [ "${http_method}" = "POST" ]; then
                  response=$(ark_listmovements "${line}")
                else
                  response=$(ark_listmovements)
                fi
                returncode=$?
                ;;
              ark_getmovement)
                response=$(ark_getmovement "$(printf '%s' "${line}" | cut -d ' ' -f2 | cut -d '/' -f3)")
                returncode=$?
                ;;
              ark_getnewaddress)
                response=$(ark_getnewaddress)
                returncode=$?
                ;;
              ark_validateaddress)
                if [ "${http_method}" = "POST" ]; then
                  response=$(ark_validateaddress "${line}")
                else
                  local raw_path raw_addr
                  raw_path=$(printf '%s' "${line}" | cut -d ' ' -f2)
                  raw_addr=
                  case "${raw_path}" in
                    /ark_validateaddress/*) raw_addr=$(ark_url_decode "${raw_path#/ark_validateaddress/}") ;;
                  esac
                  response=$(ark_validateaddress "${raw_addr}")
                fi
                returncode=$?
                ;;
              ark_watch)
                response=$(ark_watchrequest "${line}")
                returncode=$?
                ;;
              ark_unwatch)
                if [ "${http_method}" = "POST" ]; then
                  response=$(ark_unwatchrequest "$(printf '%s' "${line}" | jq -r '.id // empty')" "$(ark_request_address "${line}")" "$(printf '%s' "${line}" | jq -r '.callbackURL // empty')")
                else
                  local raw_path raw_addr
                  raw_path=$(printf '%s' "${line}" | cut -d ' ' -f2)
                  raw_addr=
                  case "${raw_path}" in
                    /ark_unwatch/*) raw_addr=$(ark_url_decode "${raw_path#/ark_unwatch/}") ;;
                  esac
                  response=$(ark_unwatchrequest "" "${raw_addr}" "")
                fi
                returncode=$?
                ;;
              ark_getactivewatches)
                response=$(ark_getactivewatches)
                returncode=$?
                ;;
              ark_send)
                response=$(ark_send "${line}")
                returncode=$?
                ;;
              ark_board_funding_address)
                response=$(ark_board_funding_address "${line}")
                returncode=$?
                ;;
              ark_board)
                response=$(ark_board "${line}")
                returncode=$?
                ;;
              ark_offboard)
                response=$(ark_offboard "${line}")
                returncode=$?
                ;;
              ark_offboardfee)
                response=$(ark_offboardfee "${line}")
                returncode=$?
                ;;
              ark_refresh)
                response=$(ark_refresh "${line}")
                returncode=$?
                ;;
              ark_getjob)
                local raw_path job_label
                raw_path=$(printf '%s' "${line}" | cut -d ' ' -f2)
                job_label=
                case "${raw_path}" in
                  /ark_getjob/*) job_label=$(ark_url_decode "${raw_path#/ark_getjob/}") ;;
                esac
                response=$(ark_getjob "${job_label}")
                returncode=$?
                ;;
              ark_onchain_getnewaddress)
                response=$(ark_onchain_getnewaddress)
                returncode=$?
                ;;
              ark_onchain_getbalance)
                response=$(ark_onchain_getbalance)
                returncode=$?
                ;;
              ark_lnpay)
                response=$(ark_lnpay "${line}")
                returncode=$?
                ;;
              ark_lncreateinvoice)
                response=$(ark_lncreateinvoice "${line}")
                returncode=$?
                ;;
              ark_lngetinvoice)
                local raw_path inv_label
                raw_path=$(printf '%s' "${line}" | cut -d ' ' -f2)
                inv_label=
                case "${raw_path}" in
                  /ark_lngetinvoice/*) inv_label=$(ark_url_decode "${raw_path#/ark_lngetinvoice/}") ;;
                esac
                response=$(ark_lngetinvoice "${inv_label}")
                returncode=$?
                ;;
              *)
                response='{"error": {"code": -32601, "message": "Method not found"}, "id": "1"}'
                returncode=1
                ;;
            esac
          fi
          ;;
        *)
          response='{"error": {"code": -32601, "message": "Method not found"}, "id": "1"}'
          returncode=1
          ;;
      esac
      response=$(printf '%s' "${response}" | jq -Mc)
      response_to_client "${response}" ${returncode}
      break
    fi
  done
  trace "[main] exiting"
  return ${returncode}
}

main
returncode=$?
trace "[requesthandler] exiting"
exit ${returncode}
