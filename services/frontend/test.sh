#!/usr/bin/env bash
# frontend 전체 테스트: 단위·통합 테스트 후 런타임 이미지를 가짜 catalog와 함께 띄워 확인한다.
set -euo pipefail
cd "$(dirname "$0")/../.."

id="frontend-test-$$"
net="$id-net" catalog="$id-catalog" web="$id-web"
tmp="$(mktemp -d)"
cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then docker logs "$web" 2>&1 | tail -20 || true; fi
  docker rm -f "$web" "$catalog" "$id-unit" "$id-noaddr" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT

fail() { echo "실패: $*" >&2; exit 1; }
build() { docker build -q -f services/frontend/Dockerfile "$@" . >/dev/null; }
# expect <상태 코드> <경로> [본문에 있어야 할 글자]
expect() {
  local code
  code="$(curl -s -m 10 -D "$tmp/head" -o "$tmp/body" -w '%{http_code}' "$url$2")" || true
  [ "$code" = "$1" ] || fail "$2: $code (기대값 $1)"
  [ -z "${3:-}" ] || grep -qF -- "$3" "$tmp/body" || fail "$2: 본문에 '$3'가 없음"
}

echo "== 단위·통합 테스트"
build --target test -t frontend-test:unit
docker run --rm --name "$id-unit" frontend-test:unit

echo "== 런타임 이미지"
build --target fakecatalog -t frontend-test:fakecatalog
build --target runtime --build-arg GIT_SHA=test-sha -t frontend-test:runtime

if docker run --name "$id-noaddr" frontend-test:runtime >/dev/null 2>&1; then fail "CATALOG_ADDR 없이 실행됨"; fi

docker network create "$net" >/dev/null
docker run -d --name "$catalog" --network "$net" --network-alias productcatalog frontend-test:fakecatalog >/dev/null
# 수집기 주소는 일부러 없는 곳으로 둔다. 그래도 정상 동작해야 한다.
docker run -d --name "$web" --network "$net" -p 127.0.0.1::8080 --memory 64m --read-only --cap-drop ALL \
  -e CATALOG_ADDR=productcatalog:50051 -e OTEL_EXPORTER_OTLP_ENDPOINT=http://no-collector:4317 \
  frontend-test:runtime >/dev/null
url="http://$(docker port "$web" 8080/tcp)"

for _ in $(seq 50); do docker exec "$web" /frontend healthcheck 2>/dev/null && break; sleep 0.2; done
docker exec "$web" /frontend healthcheck || fail "healthcheck"
[ "$(docker inspect -f '{{.Config.User}}' "$web")" = "65532:65532" ] || fail "root로 실행됨"

expect 302 /
expect 200 /products 'data-product-id="mug-white"'
expect 200 /products/mug-white '12,000원'
expect 404 /products/none '상품을 찾을 수 없습니다'
expect 200 /static/products/mug-white.svg '<svg'
grep -qi '^content-type: image/svg+xml' "$tmp/head" || fail "SVG Content-Type"
# grep -q는 먼저 끝나 docker logs를 SIGPIPE로 실패시킬 수 있어 파일로 받는다.
docker logs "$web" >"$tmp/log" 2>&1
grep -qF '"version":"test-sha"' "$tmp/log" || fail "버전 기록"
grep -qF '"trace_id":"' "$tmp/log" || fail "trace_id 로그"

docker stop -t 1 "$catalog" >/dev/null
expect 503 /products '요청 ID'
expect 200 /healthz
docker start "$catalog" >/dev/null
for _ in $(seq 50); do [ "$(curl -s -o /dev/null -w '%{http_code}' "$url/products")" = 200 ] && break; sleep 0.2; done
expect 200 /products 'data-product-id="mug-white"'

began=$SECONDS
docker stop -t 15 "$web" >/dev/null
took=$((SECONDS - began))
[ "$took" -lt 10 ] || fail "종료에 ${took}초 걸림"
[ "$(docker inspect -f '{{.State.ExitCode}}' "$web")" = 0 ] || fail "비정상 종료"

echo "frontend 테스트 통과"
