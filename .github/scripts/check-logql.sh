#!/usr/bin/env bash
# The traffic panels' queries, exactly as in the dashboards, on a real Loki with a known set of access
# log lines (spec 006 SC-006). Requires docker, jq and curl. The Loki version is the one kube-state runs.
set -euo pipefail
IMAGE="${LOKI_IMAGE:-docker.io/grafana/loki:3.7.11}"
SHOP_JSON=charts/shop-operator/files/shop-dashboard.json
PLATFORM_JSON=charts/shophub/charts/monitoring/dashboards/platform.json
A=sabcdefgh2; B=sabcdefgh3
fail() { echo "ERROR: $*" >&2; exit 1; }

name="loki-check-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$name" -p 127.0.0.1:0:3100 "$IMAGE" -config.file=/etc/loki/local-config.yaml >/dev/null
url="http://$(docker port "$name" 3100/tcp | head -1)"
for i in $(seq 90); do
  curl -sf "$url/ready" >/dev/null 2>&1 && break
  [ "$i" -lt 90 ] || { docker logs "$name" 2>&1 | tail -20; fail "Loki did not start"; }
  sleep 1
done

now="$(date +%s)"; n=0; values="[]"
add() { n=$((n + 1)); values="$(jq -c --arg t "$(( now - 60 ))$(printf %09d "$n")" --arg l "$1" '. + [[$t, $l]]' <<<"$values")"; }
req() { # count host status path client agent bytes
  local i line
  line="$(jq -nc --arg h "$2" --argjson s "$3" --arg p "$4" --arg c "$5" --arg a "$6" --argjson b "$7" \
    '{ClientHost: $c, DownstreamContentSize: $b, DownstreamStatus: $s, Duration: 1200000, RequestHost: $h, RequestMethod: "GET",
      RequestPath: $p, StartUTC: "2026-11-30T09:00:00Z", level: "info", msg: "", "request_User-Agent": $a, time: "2026-11-30T09:00:00Z"}')"
  for ((i = 0; i < $1; i++)); do add "$line"; done
}
a="$A.shops.localhost"; b="$B.shops.localhost"
req 25 "$a" 200 / 10.0.0.1 one 100
req 15 "$a" 200 /items 10.0.0.1 'two "quoted" \ back' 200
req 10 "$a" 304 / 10.0.0.2 one 0
req 4 "$a" 404 /x 10.0.0.1 one 10
req 2 "$a" 404 '/y "z"' 10.0.0.1 one 10
req 3 "$a" 400 /api 10.0.0.1 one 10
req 2 "$a" 500 /api 10.0.0.1 one 10
req 1 "${a^^}" 200 / 10.0.0.1 one 1000                  # a host is the same in capitals
req 7 "$b" 404 "/$A" 10.0.0.9 nine 5                    # the other shop, with this one's id in the path and browser
req 1 "$b" 200 / 10.0.0.9 "$a" 5
req 9 "shophub.localhost" 200 / 10.0.0.1 one 50
add "{\"RequestHost\":\"$a\",\"RequestPa"               # cut in the middle
add "{\"RequestHost\":\"$a\",\"DownstreamStatus\":200,\"RequestPath\":\"/\" broken,\"time\":\"2026-11-30T09:00:00Z\"}"   # damaged inside
add "x{\"RequestHost\":\"$a\",\"DownstreamStatus\":200,\"RequestPath\":\"/\",\"time\":\"2026-11-30T09:00:00Z\"}"   # damaged at the start
add "$(jq -nc --arg h "$a" '{DownstreamStatus: 200, RequestHost: $h, RequestPath: "/", x: 1}') {\"a\":1}"   # two in one
jq -nc --argjson v "$values" '{streams: [{stream: {namespace: "traefik", app: "traefik", log: "access"}, values: $v}]}' \
  | curl -sf -H 'Content-Type: application/json' --data-binary @- "$url/loki/api/v1/push" || fail "push"

expr() { # dashboard title -> the Loki query
  local e
  e="$(jq -r --arg t "$2" '[.panels[] | select(.title == $t) | .targets[] | select(.datasource.type == "loki" and .queryType == "instant") | .expr] | if length == 1 then .[0] else "" end' "$1")"
  [[ -n "$e" ]] || fail "$1 has not exactly one Loki query in '$2'"
  printf '%s' "${e//__SHOP__/$3}"
}
ask() { curl -s --get "$url/loki/api/v1/query" --data-urlencode "query=$1"; }
checked=0
expect() { # dashboard shop title expected
  local e got
  e="$(expr "$1" "$3" "$2")"
  for _ in $(seq 20); do
    got="$(ask "$e" | jq -c '[.data.result[] | [((.metric.host // empty), (.metric.path // empty), (.value[1] | tonumber))]] | sort | if length == 1 and (.[0] | length) == 1 then .[0][0] else . end' 2>/dev/null || true)"
    [[ "$got" == "$4" ]] && break
    sleep 1
  done
  echo "${2:-platform}: $3: $got (expected $4)"
  [[ "$got" == "$4" ]] || { ask "$e" >&2; fail "$3"; }
  checked=$((checked + 1))
}
S="$SHOP_JSON"; P="$PLATFORM_JSON"
expect "$S" "$A" "Requests (24 h)" 62
expect "$S" "$A" "Successful, 2xx and 3xx (24 h)" 51
expect "$S" "$A" "Failed, 4xx and 5xx (24 h)" 11
expect "$S" "$A" "Unique visitors (24 h)" 3
expect "$S" "$A" "Traffic (24 h)" 6610
expect "$S" "$A" "Log lines not counted (24 h)" 4
expect "$S" "$A" "404 by path (24 h)" '[["/x",4],["/y \"z\"",2]]'
expect "$S" "$B" "Requests (24 h)" 8
expect "$S" "$B" "404 by path (24 h)" "[[\"/$A\",7]]"
# A shop without requests shows 0, not "no data".
for t in "Requests (24 h)" "Successful, 2xx and 3xx (24 h)" "Failed, 4xx and 5xx (24 h)" "Unique visitors (24 h)" "Traffic (24 h)"; do
  expect "$S" szzzzzzzz7 "$t" 0
done
expect "$P" "" "Requests (24 h)" 79
expect "$P" "" "Successful, 2xx and 3xx (24 h)" 61
expect "$P" "" "Failed, 4xx and 5xx (24 h)" 18
expect "$P" "" "Unique visitors (24 h)" 5
expect "$P" "" "Traffic (24 h)" 7100
expect "$P" "" "Log lines not counted (24 h)" 4
expect "$P" "" "404 by path (24 h)" "[[\"$a\",\"/x\",4],[\"$a\",\"/y \\\"z\\\"\",2],[\"$b\",\"/$A\",7]]"
expect "$P" "" "Requests by target (24 h)" "[[\"${a^^}\",1],[\"$a\",61],[\"$b\",8],[\"shophub.localhost\",9]]"
# Every Loki query of the dashboards is one of those checked above.
total="$(jq -s '[.[].panels[].targets[] | select(.datasource.type == "loki")] | length' "$S" "$P")"
distinct="$(jq -rs '[.[].panels[].targets[] | select(.datasource.type == "loki") | .expr | select(contains("__error__") | not)] | length' "$S" "$P")"
[[ "$total" -eq 15 && "$distinct" -eq 0 ]] || fail "$total Loki queries (15 are checked), $distinct without __error__"
echo "logql OK ($checked checks)"
