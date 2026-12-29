#!/usr/bin/env bash
# 모니터링 전체 확인. 개발 구성(deploy/dev.sh)에서 실행하고, 꺼져 있으면 켠다.
# 알림은 실제 Discord 대신 가짜 수신 서버로 보낸다. 2분 지속 기준을 그대로 기다리므로 5분쯤 걸린다.
# 끝나면 Grafana, productcatalog, redis를 원래 설정으로 되돌리고 개발 구성은 켜 둔다.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

project=polyglot-shop-dev
shop=http://127.0.0.1:8081
fake=observability-test-discord empty=observability-test-grafana lowered=observability-test-lowered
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
  docker rm -f -v "$fake" "$empty" "$lowered" "$test_db" "$test_alloy" "$recreated" "$crash5" "$crash30" >/dev/null 2>&1 || true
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
api() { api_at "$grafana" "$@"; }
# api_at <Grafana 주소> <경로> [curl 옵션]
api_at() { local url=$1$2; shift 2; printf 'user = "admin:%s"\n' "$admin" | curl -sSf -m 20 -K - "$@" "$url"; }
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
docker run -d --name "$empty" --network none --memory 320m --env-file "$tmp/env" \
  -v "$PWD/observability/grafana/provisioning:/etc/grafana/provisioning:ro" \
  -v "$PWD/observability/grafana/dashboards:/etc/grafana/dashboards:ro" \
  "$(docker inspect -f '{{.Config.Image}}' "$project-grafana-1")" >/dev/null

# 받은 요청의 본문을 로그로 남기는 가짜 Discord
docker rm -f "$fake" >/dev/null 2>&1 || true
docker run -d --name "$fake" --network "${project}_grafana" --memory 64m "$caddy_image" \
  sh -c 'printf ":8080 {\n log {\n output stdout\n format json\n }\n log_append body {http.request.body}\n respond 204\n}\n" >/tmp/Caddyfile && exec caddy run --config /tmp/Caddyfile' >/dev/null
DISCORD_WEBHOOK_URL=http://$fake:8080/api/webhooks/test start_grafana || fail "가짜 웹훅으로 Grafana를 시작하지 못함"

api /api/v1/provisioning/alert-rules >"$tmp/rules"
# 서버 메모리와 디스크는 실제로 채울 수 없으므로, 기준을 0%로 낮춘 별도 Grafana로 발송과 해소를 확인한다.
# 시작하고 알리는 데 30초쯤 걸리므로 미리 켜 둔다.
# lowered_rules <기준>: 실제 규칙에서 기준과 기다리는 시간만 바꾼다. 지표는 개발 환경의 실제 값이다.
lowered_rules() {
  python3 - "$tmp/rules" "$1" >"$tmp/lowered/alerting/rules.json" <<'PY'
import json, sys
rules = [r for r in json.load(open(sys.argv[1])) if r["uid"] in ("server-memory", "disk-usage", "redis-memory")]
assert len(rules) == 3
kept = ("uid", "title", "condition", "noDataState", "execErrState", "annotations", "data")
for r in rules:
    r["data"][1]["model"]["conditions"][0]["evaluator"]["params"] = [float(sys.argv[2])]
json.dump({"apiVersion": 1, "groups": [{"orgId": 1, "name": "lowered", "folder": "lowered", "interval": "10s",
                                        "rules": [{**{k: r[k] for k in kept}, "for": "0s"} for r in rules]}]}, sys.stdout)
PY
}
mkdir -p "$tmp/lowered/alerting" "$tmp/lowered/dashboards" "$tmp/lowered/plugins"
cp -R observability/grafana/provisioning/datasources "$tmp/lowered/"
cp observability/grafana/provisioning/alerting/notifications.yaml "$tmp/lowered/alerting/"
lowered_rules 0
chmod -R a+rX "$tmp/lowered"
docker rm -f "$lowered" >/dev/null 2>&1 || true
docker create --name "$lowered" --network "${project}_grafana" --memory 320m -p 127.0.0.1::3000 --env-file "$tmp/env" \
  -e "DISCORD_WEBHOOK_URL=http://$fake:8080/api/webhooks/test" -v "$tmp/lowered:/etc/grafana/provisioning:ro" \
  "$(docker inspect -f '{{.Config.Image}}' "$project-grafana-1")" >/dev/null
docker network connect "${project}_monitoring" "$lowered"
docker start "$lowered" >/dev/null

echo "== 추적과 로그"
# 표준 입력의 조회 결과 개수
count() { python3 -c 'import json, sys; print(len(json.load(sys.stdin)["data"]["result"]))'; }
prom_count() { [[ $(prom "$1" | count) == "$2" ]]; }

wait_for 60 "모니터링 대상이 모두 정상이 아님" \
  prom_count '(probe_success or pg_up or up{job=~"probe|postgres|monitoring"}) == 1' 15

# 장바구니 지표가 있도록 한 번 담고 비운다.
curl -sSf -m 10 -o /dev/null -c "$tmp/cookies" "$shop/cart/items" -d product_id=mug-white -d quantity=1
curl -sSf -m 10 -o /dev/null -b "$tmp/cookies" "$shop/cart/items/mug-white" -d quantity=0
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

echo "== 알림 기준과 대시보드"
api '/api/search?type=dash-db' >"$tmp/dashboards"
python3 - "$tmp/rules" "$tmp/dashboards" <<'PY'
import json, sys
rules, dashboards = (json.load(open(p)) for p in sys.argv[1:])
assert {(r["uid"], r["for"]) for r in rules} == {
    ("service-down", "2m"), ("monitoring-down", "2m"), ("error-rate", "5m"), ("slow-response", "5m"),
    ("server-memory", "5m"), ("redis-memory", "5m"), ("container-restart", "0s"), ("disk-usage", "0s")}, rules
assert {d["uid"] for d in dashboards} == {"overview", "shop", "service", "server", "postgres", "redis"}, dashboards
PY

# 실제 규칙과 대시보드의 조회식을 만들어 낸 지표로 계산해 본다.
mkdir "$tmp/promtool"
python3 - "$tmp/rules" observability/grafana/dashboards/shop.json "$tmp/promtool" <<'PY'
import json, sys
rules, shop, out = json.load(open(sys.argv[1])), json.load(open(sys.argv[2])), sys.argv[3]

# Grafana의 규칙을 같은 뜻의 Prometheus 규칙으로 옮긴다.
def alert(r):
    query, threshold = r["data"]
    test = threshold["model"]["conditions"][0]["evaluator"]
    return {"alert": r["uid"], "for": r["for"], "expr": f'({query["model"]["expr"]}\n) {dict(gt=">", lt="<")[test["type"]]} {test["params"][0]}'}
json.dump({"groups": [{"name": "alerts", "rules": [alert(r) for r in rules]}]}, open(f"{out}/rules.json", "w"))

# 지표는 15초마다 하나씩, 30분 동안의 값이다.
N = 121
def series(name, value, **labels):
    text = ",".join(f'{k}="{v}"' for k, v in labels.items())
    return {"series": f"{name}{{{text}}}", "values": " ".join("_" if v is None else str(v) for v in map(value, range(N)))}
def http(code, value): return series("http_server_request_duration_seconds_count", value, service="frontend", http_response_status_code=code)
def rpc(code, value): return series("rpc_server_call_duration_seconds_count", value, service="order", rpc_status_code=code)
def expect(name, minute, **labels):
    return {"eval_time": f"{minute}m", "alertname": name, "exp_alerts": [{"exp_labels": labels}] if labels else []}
def quiet(name, *minutes): return [expect(name, m) for m in minutes]

tests = []
def case(name, inputs, alerts=(), exprs=()):
    tests.append({"name": name, "interval": "15s", "input_series": inputs, "alert_rule_test": list(alerts), "promql_expr_test": list(exprs)})

case("5분에 오류 2건은 모두 실패해도 알리지 않는다", [http("503", lambda i: i // 10)], quiet("error-rate", 10, 15, 20, 30))
case("5분에 오류 3건 이상이 이어지면 알린다", [http("200", lambda i: i // 4), http("503", lambda i: i // 6)],
     [expect("error-rate", 4), expect("error-rate", 15, service="frontend"), expect("error-rate", 30, service="frontend")])
case("gRPC 오류도 세고, 처음 나타난 오류도 알린다", [rpc("OK", lambda i: i), rpc("UNAVAILABLE", lambda i: (i - 40) // 4 + 1 if i >= 40 else None)],
     [expect("error-rate", 10), expect("error-rate", 22, service="order")])
case("한꺼번에 난 오류는 이어지지 않으면 알리지 않는다", [http("200", lambda i: i), http("503", lambda i: 0 if i < 40 else 10)], quiet("error-rate", 11, 13, 15, 16, 20))
case("요청이 많으면 오류가 3건을 넘어도 5%까지는 알리지 않는다", [http("200", lambda i: 24 * i), http("500", lambda i: i)], quiet("error-rate", 15, 30))
case("요청 형식 오류와 취소는 오류로 세지 않는다", [rpc("INVALID_ARGUMENT", lambda i: i), rpc("CANCELLED", lambda i: i)], quiet("error-rate", 15, 30))

def redis(percent, limit=1000):
    return [series("redis_memory_used_bytes", lambda i: percent * 10, service="redis", job="redis"),
            series("redis_memory_max_bytes", lambda i: limit, service="redis", job="redis")]
case("Redis 메모리 91%가 5분 넘으면 알린다", redis(91), [expect("redis-memory", 4), expect("redis-memory", 6, service="redis")])
case("Redis 메모리 89%는 알리지 않는다", redis(89), quiet("redis-memory", 6, 30))
case("Redis에 한도가 없으면 알리지 않는다", redis(91, 0), quiet("redis-memory", 6, 30))

def server(memory, disk):
    return [series("node_memory_MemTotal_bytes", lambda i: 100), series("node_memory_MemAvailable_bytes", lambda i: 100 - memory),
            series("node_filesystem_size_bytes", lambda i: 100, mountpoint="/"), series("node_filesystem_free_bytes", lambda i: 100 - disk, mountpoint="/"),
            series("node_filesystem_avail_bytes", lambda i: 100 - disk, mountpoint="/")]
fired = lambda name, minute, **labels: {"eval_time": f"{minute}m", "alertname": name, "exp_alerts": [{"exp_labels": labels}]}
case("서버 메모리 91%, 디스크 81%", server(91, 81), [expect("server-memory", 4), fired("server-memory", 6), fired("disk-usage", 1, mountpoint="/")])
case("서버 메모리 89%, 디스크 79%", server(89, 79), quiet("server-memory", 30) + quiet("disk-usage", 30))

def slow(under_1s):
    bucket = lambda le, share: series("http_server_request_duration_seconds_bucket", lambda i: share * i, service="frontend", le=le)
    return [bucket("0.5", 0), bucket("1", under_1s), bucket("5", 100), bucket("+Inf", 100)]
case("p95가 1초를 넘으면 알린다", slow(90), [expect("slow-response", 4), expect("slow-response", 7, service="frontend")])
case("1초를 넘는 요청이 4%면 알리지 않는다", slow(96), quiet("slow-response", 7, 30))

# 쇼핑 현황의 합계는 1분 막대를 더한 값이다. 새로 생긴 카운터와 재시작에도 정확해야 한다.
exprs = {p["title"]: p["targets"][0]["expr"] for p in shop["panels"] if p["type"] == "stat"}
def total(title, value):
    expr = exprs[title].replace("$__interval", "1m")
    return {"expr": f"sum_over_time((\n{expr}\n)[26m:1m])", "eval_time": "26m", "exp_samples": [{"labels": "{}", "value": value}]}
def info(service): return series("target_info", lambda i: 1, service=service)
def orders(instance, value): return series("shop_orders_total", value, service="order", instance=instance, result="created")
def signups(value): return series("shop_signups_total", value, service="user", result="created")
def added(value): return series("rpc_server_call_duration_seconds_count", value, service="cart", rpc_method="shop.cart.v1.CartService/AddItem", rpc_status_code="OK")
case("주문 7건: 새로 시작한 order의 첫 값이 2여도 센다",
     [orders("a", lambda i: min(i // 5, 5) if i < 50 else None), orders("b", lambda i: 2 if i >= 60 else None)], exprs=[total("주문", 7)])
case("가입 8건: 카운터가 막대 도중과 사이에서 0으로 돌아가도 센다",
     [info("user"), signups(lambda i: 0 if i < 10 else 3 if i < 42 else 0 if i < 46 else 4 if i < 81 else 1)], exprs=[total("가입", 8)])
case("담기 1건: 첫 담기로 생긴 카운터도 센다", [info("cart"), added(lambda i: 1 if i >= 50 else None)], exprs=[total("담기", 1)])
case("담기 0건: 요청이 없으면 빈칸이 아니라 0이다", [info("cart")], exprs=[total("담기", 0)])
case("지표가 끊겼다 이어져도 전체를 새로 센 것으로 보지 않는다",
     [info("cart"), added(lambda i: None if 40 <= i < 80 else 500 if i < 40 else 501)],
     exprs=[{**total("담기", 1), "expr": total("담기", 1)["expr"].replace("[26m:1m]", "[20m:1m]")}])
json.dump({"rule_files": ["rules.json"], "evaluation_interval": "30s", "tests": tests}, open(f"{out}/test.json", "w"))
PY
docker run --rm --network none --memory 200m --user "$(id -u)" -v "$tmp/promtool:/work:ro" --entrypoint promtool \
  "$(docker inspect -f '{{.Config.Image}}' "$project-prometheus-1")" test rules /work/test.json >"$tmp/promtool.log" 2>&1 ||
  { cat "$tmp/promtool.log" >&2; fail "알림 기준이나 집계 계산이 다름"; }
ok "알림 기준의 경계와 쇼핑 현황 집계 (만들어 낸 지표 $(python3 -c 'import json, sys; print(len(json.load(open(sys.argv[1]))["tests"]))' "$tmp/promtool/test.json")가지)"

# 모든 대시보드의 모든 조회를 화면과 같은 경로로 실행한다. 서비스 상세는 서비스마다 확인한다.
cat >"$tmp/panels.py" <<'PY'
import base64, concurrent.futures, json, os, re, sys, time, urllib.error, urllib.request
grafana, login = sys.argv[1], base64.b64encode(f'admin:{os.environ["ADMIN"]}'.encode()).decode()
services = ["frontend", "productcatalog", "user", "cart", "order", "recommendation"]
# 조용하거나 배포가 없으면 비어 있는 것이 정상이다.
may_be_empty = {"배포 기록", "서비스별 오류·경고 로그", "최근 오류·경고 로그"}
units = {"m": 60, "h": 3600, "d": 86400}

def run(job):
    name, targets, panel, seconds = job
    least = int(panel["interval"][:-1]) * units[panel["interval"][-1]] if "interval" in panel else 15
    points = panel.get("maxDataPoints", 600)
    now = int(time.time() * 1000)
    body = {"from": str(now - seconds * 1000), "to": str(now), "queries": [
        {**t, "intervalMs": max(least, seconds // points) * 1000, "maxDataPoints": points} for t in targets]}
    request = urllib.request.Request(f"{grafana}/api/ds/query", json.dumps(body).encode(),
                                     {"Content-Type": "application/json", "Authorization": f"Basic {login}"})
    try:
        results = json.load(urllib.request.urlopen(request, timeout=30))["results"]
    except urllib.error.HTTPError as e:
        return name, e.read().decode(), 0
    errors = [r["error"] for r in results.values() if r.get("error")]
    frames = [len(f["data"]["values"][0]) for r in results.values() for f in r.get("frames", []) if f["data"]["values"]]
    # 숫자 하나를 보여 주는 패널에 값이 둘 이상이면 어느 것이 맞는지 알 수 없다.
    if panel.get("type") == "stat" and panel["title"] != "서비스 상태" and sum(map(bool, frames)) > 1:
        errors.append("값이 여러 개")
    return name, "; ".join(errors), sum(frames)

jobs = []
for path in sys.argv[2:]:
    board = json.load(open(path))
    n, unit = re.fullmatch(r"now-(\d+)([mhd])", board["time"]["from"]).groups()
    seconds = int(n) * units[unit]
    for service in services if board["templating"]["list"] else [""]:
        for panel in board["panels"]:
            if panel.get("targets"):
                targets = json.loads(json.dumps(panel["targets"]).replace("$service", service))
                jobs.append((f'{board["title"]} {service} / {panel["title"]}', targets, panel, seconds))
    for a in board["annotations"]["list"]:
        target = {"refId": "A", "datasource": a["datasource"], "expr": a["expr"], "range": True}
        jobs.append((f'{board["title"]} / 표시: {a["name"]}', [target], {"title": "배포 기록", "interval": "1m", "maxDataPoints": 11000}, seconds))
bad = 0
with concurrent.futures.ThreadPoolExecutor(6) as pool:
    for job, (name, error, rows) in zip(jobs, pool.map(run, jobs)):
        # 서비스마다 쓰는 지표가 달라 서비스 상세는 frontend에서만 빈 패널을 찾는다.
        checked = job[2]["title"] not in may_be_empty and not any(f" {s} /" in name for s in services[1:])
        if error or (checked and not rows):
            print(f"{name}: {error or '값이 없음'}", file=sys.stderr)
            bad += 1
if len(jobs) < 100:
    sys.exit("대시보드 조회를 읽지 못함")
print(len(jobs))
sys.exit(bad > 0)
PY
panels_ready() { ADMIN=$1 python3 "$tmp/panels.py" "$grafana" observability/grafana/dashboards/*.json >"$tmp/panels" 2>"$tmp/panels.err"; }
raw_admin=$(docker exec "$project-grafana-1" printenv GF_SECURITY_ADMIN_PASSWORD)
# 방금 보낸 요청의 지표는 15초 뒤에 모인다.
deadline=$((SECONDS + 60))
until panels_ready "$raw_admin"; do
  ((SECONDS < deadline)) || { cat "$tmp/panels.err" >&2; fail "오류가 나거나 빈 패널이 있음"; }
  sleep 3
done
ok "알림 규칙 8개, 대시보드 6개의 모든 조회 $(cat "$tmp/panels")개"

# received <firing|resolved> <알림 이름[: 서비스]> [시각]: 가짜 서버가 그 시각(기본: 장애를 낸 때) 뒤에 받은 알림을 출력한다.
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
    service = sys.argv[2].partition(": ")[2]
    if mark in title and title.endswith(sys.argv[2]) and service in content.lower():
        print(title, content.strip(), sep="\n")
        sys.exit()
sys.exit(1)' "$1" "$2"
}
low_alerts=("서버 메모리 부족" "디스크 부족" "Redis 메모리 부족: redis")
for name in "${low_alerts[@]}"; do
  wait_for 90 "기준을 낮춰도 알림이 오지 않음: $name" received firing "$name" 0
  received firing "$name" 0 | sed 's/^/  | /'
done
# 다시 기준 아래가 되도록 100%로 올린다. 해소는 장애 알림을 기다린 뒤 확인한다.
raised_at=$(date +%s)
lowered_rules 100
api_at "http://$(docker port "$lowered" 3000/tcp)" /api/admin/provisioning/alerting/reload -X POST >/dev/null
ok "서버 메모리, 디스크, Redis 메모리 알림 도착"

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

for name in "${low_alerts[@]}"; do
  wait_for 120 "해소 알림이 오지 않음: $name" received resolved "$name" "$raised_at"
  received resolved "$name" "$raised_at" | sed 's/^/  | /'
done
docker rm -f -v "$lowered" >/dev/null
ok "서버 메모리, 디스크, Redis 메모리 해소 알림 도착"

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
