#!/usr/bin/env bash
# 모니터링 전체 확인. 개발 구성(deploy/dev.sh)에서 실행하고, 꺼져 있으면 켠다.
# 알림은 실제 Discord 대신 가짜 수신 서버로 보낸다. 2분 지속 기준을 그대로 기다리므로 4분쯤 걸린다.
# 끝나면 Grafana, productcatalog, redis를 원래 설정으로 되돌리고 개발 구성은 켜 둔다.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

project=polyglot-shop-dev
shop=http://127.0.0.1:8081
fake=observability-test-discord empty=observability-test-grafana
test_db=observability-test-postgres test_alloy=observability-test-alloy test_net=observability-test-net
# 이전 실행의 무음 설정, 알림, 지표와 섞이지 않도록 실행마다 다른 이름을 쓴다.
run=$(date +%s)
recreated=observability-test-recreated-$run crash5=observability-test-crash5-$run crash30=observability-test-crash30-$run
caddy_image=$(sed -n 's/^ *image: \(caddy:.*\)/\1/p' deploy/compose.yaml)
tmp=$(mktemp -d)

[[ -n $(docker ps -q --filter "name=^$project-grafana-1$") ]] || deploy/dev.sh up

export FRONTEND_IMAGE=$project/frontend:dev PRODUCTCATALOG_IMAGE=$project/productcatalog:dev USER_IMAGE=$project/user:dev
export CART_IMAGE=$project/cart:dev ORDER_IMAGE=$project/order:dev
export RECOMMENDATION_IMAGE=$project/recommendation:dev LOADGENERATOR_IMAGE=$project/loadgenerator:dev
if [[ -x deploy/config-hash.sh ]]; then
  while IFS= read -r line; do export "${line?}"; done < <(deploy/config-hash.sh .)
fi
compose() {
  docker compose --project-directory . -p "$project" \
    -f deploy/compose.yaml -f observability/compose.yaml -f deploy/compose.dev.yaml "$@"
}
start_grafana() { compose up -d --no-deps --no-build --wait --wait-timeout 90 grafana >"$tmp/up" 2>&1 || { cat "$tmp/up" >&2; return 1; }; }

cleanup() {
  status=$?
  trap - EXIT
  compose start productcatalog redis >/dev/null 2>&1 || true
  # 일부러 낸 반복 재시작은 15분 동안 조회에 남는다. 되돌린 뒤 실제 Discord로 가지 않게 막는다.
  silence_tests || status=1
  # .env의 웹훅 설정으로 되돌린다.
  (unset DISCORD_WEBHOOK_URL; start_grafana) || status=1
  docker rm -f -v "$fake" "$empty" "$test_db" "$test_alloy" "$recreated" "$crash5" "$crash30" >/dev/null 2>&1 || true
  docker network rm "$test_net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit "$status"
}
silence_tests() {
  [[ -n ${crashing:-} ]] || return 0
  python3 -c '
import datetime, json, sys
now = datetime.datetime.now(datetime.timezone.utc)
print(json.dumps({
    "matchers": [{"name": "service", "value": "observability-test-.*-" + sys.argv[1], "isRegex": True, "isEqual": True}],
    "startsAt": now.isoformat(), "endsAt": (now + datetime.timedelta(minutes=30)).isoformat(),
    "createdBy": "observability/test.sh", "comment": "시험용 컨테이너"}))' "$run" >"$tmp/silence"
  api /api/alertmanager/grafana/api/v2/silences -H 'Content-Type: application/json' \
    --data-binary "@$tmp/silence" >/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() { echo "실패: $*" >&2; exit 1; }
ok() { echo "통과: $*"; }
# wait_for <초> <설명> <명령...>
wait_for() {
  local deadline=$((SECONDS + $1)) what=$2
  shift 2
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || fail "$what (시간 초과)"
    sleep 1
  done
}

port=$(docker port "$project-grafana-1" 3000/tcp)
[[ $port == 127.0.0.1:* && $port != *$'\n'* ]] || fail "Grafana가 127.0.0.1 밖에도 열려 있음: $port"
grafana=http://$port
# 비밀번호가 명령 인자에 남지 않게 표준 입력으로 넘긴다.
admin=$(docker exec "$project-grafana-1" printenv GF_SECURITY_ADMIN_PASSWORD)
admin=${admin//\\/\\\\} admin=${admin//\"/\\\"}
api() { local path=$1; shift; printf 'user = "admin:%s"\n' "$admin" | curl -sSf -m 20 -K - "$@" "$grafana$path"; }
prom() { api /api/datasources/proxy/uid/prometheus/api/v1/query --data-urlencode "query=$1"; }
loki() { api /api/datasources/proxy/uid/loki/loki/api/v1/query_range -G --data-urlencode "query=$1"; }

echo "== 설정"
rendered=$(DISCORD_WEBHOOK_URL='' compose config --format json)
message=$(GRAFANA_ADMIN_PASSWORD='' compose config -q 2>&1) && fail "Grafana 비밀번호 없이 실행됨"
[[ $message == *".env에 GRAFANA_ADMIN_PASSWORD를 채우세요"* ]] || fail "비밀번호 안내 없음: $message"
python3 - "$rendered" <<'PY'
import json, sys
services = json.loads(sys.argv[1])["services"]
for name in ("docker-socket-proxy", "alloy", "prometheus", "loki", "tempo", "grafana"):
    s = services[name]
    assert "@sha256:" in s["image"] and s["mem_limit"] and s["restart"] == "unless-stopped", name
    assert s["read_only"] and s["cap_drop"] == ["ALL"], name
sockets = [n for n, s in services.items() for v in s.get("volumes", []) if v["source"].endswith("docker.sock")]
assert sockets == ["docker-socket-proxy"], sockets
PY
ok "필수 비밀번호 안내, 이미지 고정, 메모리 상한, 도커 소켓은 프록시만 사용"

# 웹훅이 빈 설정 그대로 별도 Grafana를 띄워 둔다. 결과는 알림을 기다리는 동안 확인한다.
python3 - "$rendered" >"$tmp/env" <<'PY'
import json, sys
for key, value in json.loads(sys.argv[1])["services"]["grafana"]["environment"].items():
    print(f"{key}={value}")
PY
docker rm -f "$empty" >/dev/null 2>&1 || true
docker run -d --name "$empty" --network none --memory 256m --env-file "$tmp/env" \
  -v "$PWD/observability/grafana/provisioning:/etc/grafana/provisioning:ro" \
  -v "$PWD/observability/grafana/dashboards:/etc/grafana/dashboards:ro" \
  "$(docker inspect -f '{{.Config.Image}}' "$project-grafana-1")" >/dev/null

# 받은 요청의 본문을 로그로 남기는 가짜 Discord
docker rm -f "$fake" >/dev/null 2>&1 || true
docker run -d --name "$fake" --network "${project}_grafana" --memory 64m "$caddy_image" \
  sh -c 'printf ":8080 {\n log {\n output stdout\n format json\n }\n log_append body {http.request.body}\n respond 204\n}\n" >/tmp/Caddyfile && exec caddy run --config /tmp/Caddyfile' >/dev/null
DISCORD_WEBHOOK_URL=http://$fake:8080/api/webhooks/test start_grafana || fail "가짜 웹훅으로 Grafana를 시작하지 못함"

echo "== 추적과 로그"
# 표준 입력의 조회 결과 개수
count() { python3 -c 'import json, sys; print(len(json.load(sys.stdin)["data"]["result"]))'; }
prom_count() { [[ $(prom "$1" | count) == "$2" ]]; }

wait_for 60 "모니터링 대상이 모두 정상이 아님" \
  prom_count '(probe_success or pg_up or up{job=~"probe|postgres|monitoring"}) == 1' 15

request_id=$(curl -sS -m 10 -D - -o /dev/null "$shop/products" | tr -d '\r' | sed -n 's/^x-request-id: //Ip')
[[ $request_id =~ ^[0-9a-f]{32}$ ]] || fail "응답에 X-Request-ID가 없음"
for path in /products/mug-white /products/none; do curl -sS -m 10 -o /dev/null "$shop$path"; done

trace_ready() {
  api "/api/datasources/proxy/uid/tempo/api/v2/traces/$request_id" >"$tmp/trace" &&
    python3 - "$tmp/trace" <<'PY'
import json, sys
spans = [(a["value"]["stringValue"], s)
         for r in json.load(open(sys.argv[1]))["trace"]["resourceSpans"]
         for a in r["resource"]["attributes"] if a["key"] == "service.name"
         for scope in r["scopeSpans"] for s in scope["spans"]]
assert {"frontend", "productcatalog"} <= {name for name, _ in spans}, spans
keys = {a["key"] for _, s in spans for a in s.get("attributes", [])}
assert "db.query.text" in keys, keys
assert not [k for k in keys if k.startswith(("client.", "user_agent.", "network.peer."))], keys
PY
}
wait_for 40 "한 추적에 frontend, productcatalog, DB 조회가 모이지 않음" trace_ready
ok "요청 하나를 frontend부터 DB까지 추적, 방문자 주소와 브라우저 정보는 없음"

logs_ready() {
  loki "{service=~\".+\"} |= \"$request_id\"" >"$tmp/logs" &&
    python3 - "$tmp/logs" <<'PY'
import json, sys
streams = [r["stream"] for r in json.load(open(sys.argv[1]))["data"]["result"]]
assert {s["service"] for s in streams} == {"frontend", "productcatalog"}, streams
assert all(set(s) == {"service", "level"} and s["level"] == "INFO" for s in streams), streams
PY
}
wait_for 40 "trace_id로 두 서비스의 로그를 찾지 못함" logs_ready
ok "같은 trace_id로 두 서비스의 로그 조회, 라벨은 service와 level뿐"

redis_metrics='count({job="redis", service="redis", __name__=~"redis_(up|memory_used_bytes|memory_max_bytes|evicted_keys_total|commands_processed_total)"})'
redis_ready() { [[ $(prom "$redis_metrics" | python3 -c 'import json, sys; print(json.load(sys.stdin)["data"]["result"][0]["value"][1])') == 5 ]]; }
wait_for 40 "Redis 지표가 모이지 않음" redis_ready
ok "Redis의 상태, 메모리, 제거된 키 수, 명령 수 수집"

echo "== 장애 알림 (2분 지속 기준을 기다리는 동안 다른 항목도 확인)"
stopped=$SECONDS stopped_at=$(date +%s)
compose stop productcatalog redis >/dev/null 2>&1

# run_test_container <이름> <셸 명령>: 이 프로젝트의 서비스처럼 보이는 컨테이너를 새로 만든다.
run_test_container() {
  docker rm -f "$1" >/dev/null 2>&1 || true
  docker run -d --name "$1" --network none --memory 16m --restart unless-stopped \
    --label "com.docker.compose.project=$project" --label "com.docker.compose.service=$1" \
    "$caddy_image" sh -c "$2" >/dev/null
}
crashing=1
run_test_container "$crash5" 'sleep 5; exit 1'
run_test_container "$crash30" 'sleep 30; exit 1'

wait_for 60 "웹훅이 비면 Grafana가 시작하지 못함" \
  docker exec "$empty" wget -q -O /dev/null http://127.0.0.1:3000/api/health
docker rm -f -v "$empty" >/dev/null
ok "웹훅이 비어도 Grafana 실행"

[[ $(curl -s -o /dev/null -w '%{http_code}' "$grafana/api/search") == 401 ]] || fail "로그인하지 않고 Grafana 조회됨"
[[ $(curl -s -o /dev/null -w '%{http_code}' "$grafana/api/user/signup" -H 'Content-Type: application/json' -d '{"email":"a@example.com"}') == 4* ]] || fail "가입할 수 있음"
ok "Grafana 익명 접속과 가입 차단"

# proxy_status <요청 줄>: Alloy 컨테이너에서 도커 소켓 프록시에 요청한다.
proxy_status() {
  docker exec "$project-alloy-1" bash -c \
    'exec 3<>/dev/tcp/docker-socket-proxy/2375; printf "%s HTTP/1.0\r\nHost: docker\r\nContent-Length: 0\r\n\r\n" "$1" >&3; read -r _ code _ <&3; echo "$code"' _ "$1"
}
[[ $(proxy_status 'GET /v1.44/containers/json') == 200 ]] || fail "허용한 컨테이너 목록 조회가 막힘"
for request in 'POST /v1.44/containers/create' "POST /v1.44/containers/$project-frontend-1/restart" 'GET /v1.44/images/json' \
  'GET /v1.44/containers/../images/json' "GET /v1.44/containers/$project-postgres-1/archive?path=/etc" 'DELETE /v1.44/containers/x'; do
  code=$(proxy_status "$request")
  [[ $code == 40[35] ]] || fail "도커 소켓 프록시가 막지 않음: $request ($code)"
done
ok "도커 소켓 프록시는 조회만 허용"

# 특수문자가 든 비밀번호로 만든 별도 DB에 같은 Alloy 설정으로 접속한다.
image_of() { docker inspect -f '{{.Config.Image}}' "$project-$1-1"; }
# shellcheck disable=SC2016 # 특수문자를 그대로 시험한다.
password='a$b#c@:/?%2B+&"\x'"'"
printf 'POSTGRES_USER=monitor\nPOSTGRES_DB=postgres\nPOSTGRES_PASSWORD=%s\n' "$password" >"$tmp/db.env"
printf 'COMPOSE_PROJECT=none\nMONITOR_DB_PASSWORD=%s\n' "$password" >"$tmp/alloy.env"
docker rm -f -v "$test_db" "$test_alloy" >/dev/null 2>&1 || true
docker network inspect "$test_net" >/dev/null 2>&1 || docker network create "$test_net" >/dev/null
docker run -d --name "$test_db" --network "$test_net" --network-alias postgres --memory 200m \
  --env-file "$tmp/db.env" "$(image_of postgres)" >/dev/null
docker run -d --name "$test_alloy" --network "$test_net" --memory 300m --env-file "$tmp/alloy.env" \
  -v "$PWD/observability/alloy:/etc/alloy:ro" "$(image_of alloy)" \
  run --stability.level=public-preview --disable-reporting --storage.path=/tmp/alloy /etc/alloy/config.alloy >/dev/null
wait_for 60 "특수문자가 든 비밀번호로 DB 지표를 수집하지 못함" docker exec "$test_alloy" bash -c \
  'exec 3<>/dev/tcp/127.0.0.1/12345; printf "GET /api/v0/component/postgres_database.server/prometheus.exporter.postgres.default/metrics HTTP/1.0\r\n\r\n" >&3; grep -qx "pg_up 1" <&3'
docker rm -f -v "$test_db" "$test_alloy" >/dev/null
ok "특수문자가 든 DB 비밀번호로 지표 수집"

api /api/v1/provisioning/alert-rules >"$tmp/rules"
api '/api/search?type=dash-db' >"$tmp/dashboards"
python3 - "$tmp/rules" "$tmp/dashboards" <<'PY'
import json, sys
rules, dashboards = (json.load(open(p)) for p in sys.argv[1:])
assert {(r["uid"], r["for"]) for r in rules} == {
    ("service-down", "2m"), ("monitoring-down", "2m"), ("error-rate", "5m"), ("slow-response", "5m"),
    ("server-memory", "5m"), ("container-restart", "0s"), ("disk-usage", "0s")}, rules
assert {d["uid"] for d in dashboards} == {"overview", "service", "server", "postgres"}, dashboards
PY
# 대시보드의 모든 지표 조회가 오류 없이 값을 돌려주는지 확인한다.
python3 - observability/grafana/dashboards/*.json >"$tmp/queries" <<'PY'
import json, sys
for path in sys.argv[1:]:
    for panel in json.load(open(path))["panels"]:
        exprs = [t["expr"] for t in panel.get("targets", []) if t["datasource"]["type"] == "prometheus"]
        if exprs:
            print(panel["title"], *(" ".join(e.split()).replace("$__rate_interval", "5m").replace("$service", "frontend") for e in exprs), sep="\t")
PY
[[ $(wc -l <"$tmp/queries") -ge 30 ]] || fail "대시보드 조회를 읽지 못함"
while IFS=$'\t' read -r -a panel; do
  total=0
  for expr in "${panel[@]:1}"; do
    n=$(prom "$expr" | count) || fail "대시보드 조회 오류: ${panel[0]}"
    ((total += n)) || true
  done
  ((total > 0)) || fail "대시보드의 빈 패널: ${panel[0]}"
done <"$tmp/queries"
ok "알림 규칙 7개, 대시보드 4개의 모든 지표 조회"

# 배포와 복구처럼 같은 서비스를 네 번 새로 만든다. 매번 새 컨테이너가 지표에 보일 때까지 기다린다.
for n in 1 2 3 4 5; do
  run_test_container "$recreated" 'exec sleep 600'
  wait_for 30 "새로 만든 컨테이너가 지표에 보이지 않음" \
    prom_count "count by (container) (last_over_time(container_start_time_seconds{service=\"$recreated\"}[5m]))" "$n"
done
restart_query=$(python3 -c '
import json, sys
print(next(r for r in json.load(open(sys.argv[1])) if r["uid"] == "container-restart")["data"][0]["model"]["expr"])' "$tmp/rules")
prom "$restart_query" | python3 -c '
import json, sys
values = {r["metric"]["service"]: float(r["value"][1]) for r in json.load(sys.stdin)["data"]["result"]}
assert values[sys.argv[1]] == 0, values' "$recreated" || fail "새로 만든 컨테이너를 재시작으로 셈"
ok "같은 서비스를 네 번 새로 만들어도 재시작 0번"

# received <firing|resolved> <알림 이름: 서비스> [시각]: 가짜 서버가 그 시각(기본: 장애를 낸 때) 뒤에 받은 알림을 출력한다.
# 직전 실행의 알림이 늦게 올 수 있으므로 시각을 확인한다.
received() {
  docker logs --since "${3:-$stopped_at}" "$fake" 2>/dev/null | python3 -c '
import json, sys
mark = {"firing": "[장애]", "resolved": "[해소]"}[sys.argv[1]]
for line in sys.stdin.readlines():
    try:
        message = json.loads(json.loads(line)["body"])
        title, content = message["embeds"][0]["title"], message["content"]
    except (ValueError, KeyError, TypeError):
        continue
    if mark in title and title.endswith(sys.argv[2]) and sys.argv[2].split(": ")[1] in content:
        print(title, content.strip(), sep="\n")
        sys.exit()
sys.exit(1)' "$1" "$2"
}
down="서비스 중단: productcatalog" restarting="컨테이너 반복 재시작"
for name in "$crash5" "$crash30"; do
  wait_for $((240 - (SECONDS - stopped))) "반복 재시작 알림이 오지 않음: $name" received firing "$restarting: $name"
  received firing "$restarting: $name" | sed 's/^/  | /'
done
ok "5초, 30초마다 죽는 컨테이너의 반복 재시작 알림 도착"

wait_for $((240 - (SECONDS - stopped))) "중단 알림이 오지 않음" received firing "$down"
elapsed=$((SECONDS - stopped))
((elapsed >= 120)) || fail "2분이 되기 전에 알림이 옴: ${elapsed}초"
received firing "$down" | sed 's/^/  | /'
ok "productcatalog를 멈추고 ${elapsed}초 뒤 중단 알림 도착"
# Redis가 없으면 cart도 요청을 처리하지 못하므로 함께 알려야 한다.
for name in redis cart; do
  wait_for $((240 - (SECONDS - stopped))) "중단 알림이 오지 않음: $name" received firing "서비스 중단: $name"
done
ok "함께 멈춘 Redis와 그 영향을 받은 cart도 중단 알림 도착"

restarted=$SECONDS restarted_at=$(date +%s)
compose start productcatalog redis >/dev/null 2>&1
wait_for 180 "해소 알림이 오지 않음" received resolved "$down" "$restarted_at"
received resolved "$down" "$restarted_at" | sed 's/^/  | /'
ok "다시 켜고 $((SECONDS - restarted))초 뒤 해소 알림 도착"
# 되돌린 Grafana가 실제 Discord로 해소를 알리지 않도록 모두 풀릴 때까지 기다린다.
for name in redis cart; do
  wait_for $((180 - (SECONDS - restarted))) "해소 알림이 오지 않음: $name" received resolved "서비스 중단: $name" "$restarted_at"
done
ok "Redis와 cart도 재시작 없이 해소"

# 새로 만든 지 1분 넘게 지나 규칙이 여러 번 판단한 뒤에도 알림이 없어야 한다.
! received firing "$restarting: $recreated" >/dev/null || fail "새로 만든 컨테이너로 반복 재시작 알림이 옴"
ok "새로 만든 컨테이너로는 반복 재시작 알림이 없음"

echo "모든 확인 통과"
