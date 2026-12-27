#!/usr/bin/env bash
# frontend 전체 테스트: 단위·통합 테스트 후 런타임 이미지를 가짜 catalog, user와 함께 띄워 확인한다.
set -euo pipefail
cd "$(dirname "$0")/../.."

id="frontend-test-$$"
net="$id-net" catalog="$id-catalog" user="$id-user" web="$id-web"
tmp="$(mktemp -d)"
cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then docker logs "$web" 2>&1 | tail -20 || true; fi
  docker rm -f "$web" "$catalog" "$user" "$id-unit" "$id-noaddr" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  # 이번 실행의 이름만 지운다. 빌드 캐시는 남아 다음 실행이 빠르다.
  docker rmi "$id:unit" "$id:runtime" "$id:fakecatalog" "$id:fakeuser" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT

fail() { echo "실패: $*" >&2; exit 1; }
build() { docker build -q -f services/frontend/Dockerfile "$@" . >/dev/null; }
# expect <상태 코드> <경로> [본문에 있어야 할 글자] [curl 옵션...]
expect() {
  local code
  code="$(curl -s -m 10 -D "$tmp/head" -o "$tmp/body" -w '%{http_code}' "${@:4}" "$url$2")" || true
  [ "$code" = "$1" ] || fail "$2: $code (기대값 $1)"
  [ -z "${3:-}" ] || grep -qF -- "$3" "$tmp/body" || fail "$2: 본문에 '$3'가 없음"
}

# 메모리를 아끼려고 빌드는 하나씩 한다.
echo "== 이미지 빌드"
build --target test -t "$id:unit"
build --target fakecatalog -t "$id:fakecatalog"
build --target fakeuser -t "$id:fakeuser"
build --target runtime --build-arg GIT_SHA=test-sha -t "$id:runtime"

echo "== 단위·통합 테스트와 런타임 이미지 검사를 동시에 실행"
docker run --rm --name "$id-unit" "$id:unit" >"$tmp/unit" 2>&1 &
unit=$!

for missing in CATALOG_ADDR USER_ADDR; do
  other=USER_ADDR
  [ "$missing" = CATALOG_ADDR ] || other=CATALOG_ADDR
  if docker run --rm --name "$id-noaddr" -e "$other=none:50051" "$id:runtime" >"$tmp/noaddr" 2>&1; then fail "$missing 없이 실행됨"; fi
  grep -qF "$missing is required" "$tmp/noaddr" || fail "$missing 안내 없음"
done

docker network create "$net" >/dev/null
docker run -d --name "$catalog" --network "$net" --network-alias productcatalog "$id:fakecatalog" >/dev/null
docker run -d --name "$user" --network "$net" --network-alias user "$id:fakeuser" >/dev/null
# 수집기 주소는 일부러 없는 곳으로 둔다. 그래도 정상 동작해야 한다.
docker run -d --name "$web" --network "$net" -p 127.0.0.1::8080 --memory 64m --read-only --cap-drop ALL \
  -e CATALOG_ADDR=productcatalog:50051 -e USER_ADDR=user:50051 -e OTEL_EXPORTER_OTLP_ENDPOINT=http://no-collector:4317 \
  "$id:runtime" >/dev/null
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

email="shopper-$$@test.invalid" password="test-only-$$-password"
form=(--data-urlencode "email=$email" --data-urlencode "password=$password" --data-urlencode next=/products/mug-white)
# 배포 환경처럼 앞단 프록시의 헤더를 붙인다.
proxy=(-H "X-Forwarded-Proto: https" -H "X-Forwarded-For: 203.0.113.77")
expect 200 /signup 'autocomplete="new-password"'
expect 303 /signup '' "${form[@]}" "${proxy[@]}"
grep -qi '^location: /products/mug-white' "$tmp/head" || fail "가입 후 이동"
grep -qi '^set-cookie: session=.*HttpOnly; Secure; SameSite=Lax' "$tmp/head" || fail "쿠키 속성"
token="$(sed -n 's/^[Ss]et-[Cc]ookie: session=\([^;]*\).*/\1/p' "$tmp/head")"
[ -n "$token" ] || fail "세션 쿠키 없음"
cookie=(-H "Cookie: session=$token" "${proxy[@]}")
expect 200 /products "$email" "${cookie[@]}"
expect 409 /signup '이미 가입한 이메일' "${form[@]}" "${proxy[@]}"
expect 401 /login '이메일 또는 비밀번호가 올바르지 않습니다' -d "email=$email&password=wrong-password" "${proxy[@]}"
expect 403 /login '' "${form[@]}" -H 'Origin: https://evil.example'

# 응답 없음(pause)과 중단(stop) 모두 상품 화면은 1초 안에 열린다.
docker pause "$user" >/dev/null
expect 200 /products 'data-product-id="mug-white"' "${cookie[@]}" -m 1
docker unpause "$user" >/dev/null
docker stop -t 1 "$user" >/dev/null
expect 200 /products 'data-product-id="mug-white"' "${cookie[@]}" -m 1
if grep -qF '로그아웃' "$tmp/body"; then fail "user가 멈췄는데 계정 영역이 보임"; fi
expect 503 /login '요청 ID' "${form[@]}" "${proxy[@]}"
expect 503 /logout '로그아웃하지 못했습니다' -X POST "${cookie[@]}"
if grep -qi '^set-cookie:' "$tmp/head"; then fail "로그아웃 실패인데 쿠키를 바꿈"; fi
# 가짜 user는 메모리에만 저장하므로 다시 켜면 이전 세션이 무효가 된다.
docker start "$user" >/dev/null
for _ in $(seq 50); do expect 200 /products '' "${cookie[@]}"; grep -qF '>로그인</a>' "$tmp/body" && break; sleep 0.2; done
grep -qi '^set-cookie: session=;' "$tmp/head" || fail "무효인 쿠키를 지우지 않음"
expect 303 /signup '' "${form[@]}" "${proxy[@]}"
expect 303 /logout '' -X POST -H "Cookie: $(sed -n 's/^[Ss]et-[Cc]ookie: \([^;]*\).*/\1/p' "$tmp/head")"
grep -qi '^set-cookie: session=;' "$tmp/head" || fail "로그아웃 쿠키 삭제"

# grep -q는 먼저 끝나 docker logs를 SIGPIPE로 실패시킬 수 있어 파일로 받는다.
docker logs "$web" >"$tmp/log" 2>&1
grep -qF '"version":"test-sha"' "$tmp/log" || fail "버전 기록"
grep -qF '"trace_id":"' "$tmp/log" || fail "trace_id 로그"
for secret in "$email" "shopper-$$" "$password" "$token" 203.0.113.77; do
  if grep -qF -- "$secret" "$tmp/log"; then fail "로그에 개인정보나 비밀 값이 남음"; fi
done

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

wait "$unit" || { cat "$tmp/unit"; fail "단위·통합 테스트"; }
grep '^ok' "$tmp/unit"

echo "frontend 테스트 통과"
