#!/usr/bin/env bash
# 1단계 전체 흐름 확인: phase1.sh <쇼핑몰 주소> <Grafana 주소>
#   개발: tests/e2e/phase1.sh http://127.0.0.1:8081 http://127.0.0.1:3001
#   운영: tests/e2e/phase1.sh http://127.0.0.1 http://127.0.0.1:3000
# 목록, 검색, 상세, 404와 요청 하나의 추적·로그 연결을 확인한다. 조회만 하며, 1분 안에 끝난다.
# Grafana 비밀번호는 GRAFANA_PASSWORD에서 받고, 없으면 그 포트를 연 컨테이너에서 읽는다. 화면에는 남기지 않는다.
set -euo pipefail

[[ $# -eq 2 && $1 == http*://* && $2 == http*://* ]] || { echo "사용법: $0 <쇼핑몰 주소> <Grafana 주소>" >&2; exit 2; }
shop=${1%/} grafana=${2%/}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "실패: $*" >&2; exit 1; }
ok() { echo "통과: $*"; }

# get <경로> [curl 인자...]. 상태 코드는 code, 본문은 $tmp/body, 헤더는 $tmp/head에 남긴다.
get() {
  local path=$1
  shift
  code=$(curl -sS -m 5 -D "$tmp/head" -o "$tmp/body" -w '%{http_code}' "$@" "$shop$path") || fail "$path 접속 실패"
}
has() { grep -qF -- "$1" "$tmp/body"; }
header() { tr -d '\r' <"$tmp/head" | sed -n "s/^$1: //Ip"; }
ids() { sed -n 's/.*<li data-product-id="\([^"]*\)".*/\1/p' "$tmp/body"; }

# --- 목록
get /
[[ $code == 302 && $(header location) == /products ]] || fail "/ 가 /products로 이동하지 않음: $code"
get /products
[[ $code == 200 ]] || fail "목록 응답 $code"
[[ $(ids | sort -u | wc -l) == 12 ]] || fail "상품이 12개가 아님: $(ids | wc -l)개"
{ has '화이트 머그컵' && has '12,000원'; } || fail "목록에 이름이나 가격이 없음"
[[ $(header content-security-policy) == "default-src 'self'" ]] || fail "Content-Security-Policy가 없음"
grep -o 'src="/static/products/[^"]*"' "$tmp/body" | cut -d '"' -f 2 | sort -u >"$tmp/images"
[[ $(wc -l <"$tmp/images") == 12 ]] || fail "상품 그림 주소가 12개가 아님"
while IFS= read -r image; do
  get "$image"
  [[ $code == 200 && $(header content-type) == image/svg+xml* ]] || fail "그림 $image 응답 $code"
done <"$tmp/images"
ok "목록: 상품 12개와 그림, 가격, / 이동"

# --- 검색
get /products -G --data-urlencode 'q=머그'
[[ $code == 200 && $(ids) == mug-white ]] || fail "'머그' 검색 결과가 mug-white 하나가 아님: $code $(ids | xargs)"
get /products -G --data-urlencode 'q=%'
{ [[ $code == 200 && -z $(ids) ]] && has '찾는 상품이 없습니다'; } || fail "'%'를 글자 그대로 검색하지 않음: $code"
get /products -G --data-urlencode 'q=<script>'
{ [[ $code == 200 ]] && has '&lt;script&gt;' && ! has '<script>'; } || fail "검색어를 이스케이프하지 않음: $code"
ok "검색: 결과 있음, 결과 없음, 특수문자"

# --- 조건과 정렬. 가격은 상품 데이터에서 바뀔 수 있으므로 순서만 본다.
prices() { sed -n 's/.*class="price">\([0-9,]*\)원.*/\1/p' "$tmp/body" | tr -d ,; }
get /products -G --data-urlencode 'category=주방'
[[ $code == 200 && $(ids | sort | xargs) == "glass-tumbler linen-apron mug-white wood-tray" ]] || fail "주방 상품이 다름: $(ids | xargs)"
get /products -G --data-urlencode 'category=주방' --data-urlencode 'brand=하루그릇' -d price=under-20000 -d sort=price-desc
[[ $code == 200 && $(ids | xargs) == "glass-tumbler mug-white" ]] || fail "조건을 함께 적용한 결과가 다름: $(ids | xargs)"
total=0
for band in under-20000 20000-30000 over-30000; do
  get "/products?price=$band"
  total=$((total + $(ids | wc -l)))
done
[[ $total == 12 ]] || fail "가격 구간의 합이 12개가 아님: $total"
get '/products?sort=price-asc'
[[ $(prices | wc -l) == 12 && $(prices) == "$(prices | sort -n)" ]] || fail "낮은가격순이 아님: $(prices | xargs)"
get '/products?sort=price-desc'
[[ $(prices | wc -l) == 12 && $(prices) == "$(prices | sort -nr)" ]] || fail "높은가격순이 아님: $(prices | xargs)"
ok "조건과 정렬: 카테고리, 브랜드, 가격, 낮은가격순, 높은가격순"

# --- 없는 상품
get /products/none
{ [[ $code == 404 ]] && has '상품을 찾을 수 없습니다'; } || fail "없는 상품 응답 $code"
ok "없는 상품: 404 안내 화면"

# --- 상세. 이 요청 하나를 추적과 로그에서 찾는다.
get /products/mug-white
{ [[ $code == 200 ]] && has 'data-product-id="mug-white"' && has '화이트 머그컵' && has '12,000원'; } || fail "상세 응답 $code"
trace_id=$(header x-request-id)
[[ $trace_id =~ ^[0-9a-f]{32}$ ]] || fail "응답의 X-Request-ID가 trace_id가 아님"
ok "상세: 이름, 가격"

# --- 추적과 로그
password=${GRAFANA_PASSWORD:-}
if [[ -z $password ]]; then
  port=${grafana##*:}
  [[ $port =~ ^[0-9]+$ ]] || fail "GRAFANA_PASSWORD를 지정하세요"
  container=$(docker ps -q --filter "publish=$port") || fail "docker를 쓸 수 없음. GRAFANA_PASSWORD를 지정하세요"
  [[ -n $container && $container != *$'\n'* ]] || fail "$port 포트를 연 Grafana 컨테이너가 없음"
  password=$(docker exec "$container" printenv GF_SECURITY_ADMIN_PASSWORD) || fail "Grafana 비밀번호를 읽지 못함"
fi
password=${password//\\/\\\\} password=${password//\"/\\\"}
# 비밀번호가 명령 인자에 남지 않게 표준 입력으로 넘긴다.
api() {
  local path=$1
  shift
  printf 'user = "admin:%s"\n' "$password" | curl -sSf -m 5 -K - "$@" "$grafana$path"
}
# 틀린 비밀번호로 반복하면 Grafana가 계정을 5분 동안 잠그므로 먼저 한 번만 확인한다.
api /api/user >/dev/null || fail "Grafana에 로그인하지 못함"

# frontend 요청 → frontend의 gRPC 호출 → productcatalog → DB 조회가 부모·자식으로 이어져야 한다.
trace_linked() {
  api "/api/datasources/proxy/uid/tempo/api/v2/traces/$trace_id" >"$tmp/trace" && python3 - "$tmp/trace" <<'PY'
import json, sys
spans = {}
for r in json.load(open(sys.argv[1]))["trace"]["resourceSpans"]:
    service = next(a["value"]["stringValue"] for a in r["resource"]["attributes"] if a["key"] == "service.name")
    for scope in r["scopeSpans"]:
        for s in scope["spans"]:
            spans[s["spanId"]] = (service, s)
chains = []
for service, span in spans.values():
    if service != "productcatalog" or not any(a["key"] == "db.query.text" for a in span.get("attributes", [])):
        continue
    chain = ["DB 조회"]
    while span.get("parentSpanId") in spans:
        service, span = spans[span["parentSpanId"]]
        if chain[-1] != service:
            chain.append(service)
    assert not span.get("parentSpanId"), "최상위 span이 없음"
    chains.append(chain)
# 추천도 productcatalog를 부르므로 DB 조회가 여러 개다.
assert ["DB 조회", "productcatalog", "frontend"] in chains, chains
PY
}
logs_linked() {
  api /api/datasources/proxy/uid/loki/loki/api/v1/query_range -G \
    --data-urlencode "query={service=~\".+\"} | json | trace_id=\"$trace_id\"" >"$tmp/logs" && python3 - "$tmp/logs" <<'PY'
import json, sys
services = {r["stream"]["service"] for r in json.load(open(sys.argv[1]))["data"]["result"]}
assert services == {"frontend", "productcatalog", "recommendation"}, services
PY
}
# wait_for <설명> <명령>. 수집에는 몇 초가 걸리므로 두 확인을 합쳐 최대 40초 기다린다.
deadline=$((SECONDS + 40))
wait_for() {
  until "$2" 2>"$tmp/error"; do
    ((SECONDS < deadline)) || fail "$1: $(tail -n 1 "$tmp/error")"
    sleep 0.5
  done
}
wait_for "추적이 frontend부터 DB까지 이어지지 않음" trace_linked
ok "추적: frontend → productcatalog → DB 조회"
wait_for "같은 trace_id로 부른 서비스의 로그를 찾지 못함" logs_linked
ok "로그: 같은 trace_id로 frontend, productcatalog, recommendation"
echo "모든 확인 통과 (${SECONDS}초, trace_id $trace_id)"
