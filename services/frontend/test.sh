#!/usr/bin/env bash
# frontend 전체 테스트: 단위·통합 테스트 후 런타임 이미지를 가짜 catalog, user, cart, order, recommendation과 함께 띄워 확인한다.
set -euo pipefail
cd "$(dirname "$0")/../.."

id="frontend-test-$$"
net="$id-net" catalog="$id-catalog" user="$id-user" cart="$id-cart" order="$id-order" rec="$id-recommendation" web="$id-web"
tmp="$(mktemp -d)"
cleanup() {
  status=$?
  if [ "$status" -ne 0 ]; then docker logs "$web" 2>&1 | tail -20 || true; fi
  docker rm -f "$web" "$catalog" "$user" "$cart" "$order" "$rec" "$id-unit" "$id-noaddr" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  # 이번 실행의 이름만 지운다. 빌드 캐시는 남아 다음 실행이 빠르다.
  docker rmi "$id:unit" "$id:runtime" "$id:fakes" >/dev/null 2>&1 || true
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
build --target fakes -t "$id:fakes"
build --target runtime --build-arg GIT_SHA=test-sha -t "$id:runtime"

echo "== 단위·통합 테스트와 런타임 이미지 검사를 동시에 실행"
docker run --rm --name "$id-unit" "$id:unit" >"$tmp/unit" 2>&1 &
unit=$!

addresses=(CATALOG_ADDR=productcatalog:50051 USER_ADDR=user:50051 CART_ADDR=cart:50051 ORDER_ADDR=order:50051 RECOMMENDATION_ADDR=recommendation:50051)
for missing in "${addresses[@]}"; do
  others=()
  for a in "${addresses[@]}"; do [ "$a" = "$missing" ] || others+=(-e "$a"); done
  if docker run --rm --name "$id-noaddr" "${others[@]}" "$id:runtime" >"$tmp/noaddr" 2>&1; then fail "$missing 없이 실행됨"; fi
  grep -qF "${missing%%=*} is required" "$tmp/noaddr" || fail "$missing 안내 없음"
done

docker network create "$net" >/dev/null
# fake <컨테이너> <서비스 이름> <실행 파일> [docker 옵션...]
fake() { docker run -d --name "$1" --network "$net" --network-alias "$2" "${@:4}" "$id:fakes" "$3" >/dev/null; }
fake "$catalog" productcatalog /fakecatalog
fake "$user" user /fakeuser
fake "$cart" cart /fakecart
fake "$order" order /fakeorder -e CART_ADDR=cart:50051 -e CATALOG_ADDR=productcatalog:50051
fake "$rec" recommendation /fakerecommendation
# 수집기 주소는 일부러 없는 곳으로 둔다. 그래도 정상 동작해야 한다.
docker run -d --name "$web" --network "$net" -p 127.0.0.1::8080 --memory 64m --read-only --cap-drop ALL \
  "${addresses[@]/#/--env=}" -e OTEL_EXPORTER_OTLP_ENDPOINT=http://no-collector:4317 \
  "$id:runtime" >/dev/null
url="http://$(docker port "$web" 8080/tcp)"

for _ in $(seq 50); do docker exec "$web" /frontend healthcheck 2>/dev/null && break; sleep 0.2; done
docker exec "$web" /frontend healthcheck || fail "healthcheck"
[ "$(docker inspect -f '{{.Config.User}}' "$web")" = "65532:65532" ] || fail "root로 실행됨"

expect 302 /
expect 200 /products 'data-product-id="mug-white"'
expect 200 /products/mug-white '12,000원'
expect 200 '/products?category=%EC%A3%BC%EB%B0%A9&price=under-20000&sort=price-desc' '<b>2</b>개'
expect 200 /static/icons/cart.svg '<svg'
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

# 비회원으로 담고 가입하면 합쳐지고, 주문하면 장바구니가 비워진다.
cookie_of() { sed -n "s/^[Ss]et-[Cc]ookie: $1=\([^;]*\).*/\1/p" "$tmp/head"; }
hidden() { sed -n "s/.*name=\"$1\" value=\"\([^\"]*\)\".*/\1/p" "$tmp/body"; }
expect 200 /products/mug-white '장바구니에 담기'
expect 303 /cart/items '' -d 'product_id=mug-white&quantity=2' "${proxy[@]}"
grep -qi '^set-cookie: cart=.*HttpOnly; Secure; SameSite=Lax' "$tmp/head" || fail "장바구니 쿠키 속성"
guest="$(cookie_of cart)"
expect 200 /cart '24,000원' -H "Cookie: cart=$guest"
expect 303 /checkout '' -H "Cookie: cart=$guest"
grep -qi '^location: /login?next=%2Fcheckout' "$tmp/head" || fail "비로그인 주문은 로그인 화면으로"
buyer="buyer-$$@test.invalid"
expect 303 /signup '' --data-urlencode "email=$buyer" --data-urlencode "password=$password" -H "Cookie: cart=$guest" "${proxy[@]}"
grep -qi '^set-cookie: cart=;' "$tmp/head" || fail "합친 뒤 장바구니 쿠키 삭제"
session="$(cookie_of session)"
buyer_cookie=(-H "Cookie: session=$session" "${proxy[@]}")
expect 200 /cart '24,000원' "${buyer_cookie[@]}"
expect 303 /cart/items/mug-white '' -d quantity=3 "${buyer_cookie[@]}"
expect 200 /checkout '36,000원' "${buyer_cookie[@]}"
order_form=(-d "idempotency_key=$(hidden idempotency_key)")
expect 409 /orders '가격이나 장바구니가 바뀌었습니다' "${order_form[@]}" -d expected_total=1 "${buyer_cookie[@]}"
docker stop -t 1 "$order" >/dev/null
expect 503 /orders '주문이 접수되었는지' "${order_form[@]}" -d expected_total=36000 "${buyer_cookie[@]}"
expect 200 /products 'data-product-id="mug-white"' "${buyer_cookie[@]}" -m 1
docker start "$order" >/dev/null
for _ in $(seq 50); do [ "$(curl -s -o /dev/null -w '%{http_code}' "${buyer_cookie[@]}" "$url/orders")" = 200 ] && break; sleep 0.2; done
expect 303 /orders '' "${order_form[@]}" -d expected_total=36000 "${buyer_cookie[@]}"
placed="$(sed -n 's/^[Ll]ocation: \([^[:space:]]*\).*/\1/p' "$tmp/head")"
expect 303 /orders '' "${order_form[@]}" -d expected_total=36000 "${buyer_cookie[@]}"
grep -qF "$placed" "$tmp/head" || fail "같은 키로 다른 주문이 생김"
expect 200 "$placed" '주문 접수' "${buyer_cookie[@]}"
expect 200 /orders "href=\"$placed\"" "${buyer_cookie[@]}"
expect 200 /cart '장바구니가 비어 있습니다' "${buyer_cookie[@]}"
expect 403 /orders '' "${order_form[@]}" "${buyer_cookie[@]}" -H 'Origin: https://evil.example'
docker pause "$cart" >/dev/null
expect 200 /products '' "${buyer_cookie[@]}" -m 1
expect 503 /cart '요청 ID' "${buyer_cookie[@]}" -m 2
docker unpause "$cart" >/dev/null

# 추천이 응답하지 않거나(pause) 중단돼도(stop) 화면은 바로 열리고 영역만 없다. 첫 화면만 최대 500ms 기다린다.
title='함께 보면 좋은 상품'
without_recommendation() {
  local path limit=0.9
  for _ in 1 2 3 4; do
    for path in /products/mug-white /cart; do
      expect 200 "$path" '장바구니' -m "$limit"
      if grep -qF "$title" "$tmp/body"; then fail "추천이 멈췄는데 $path에 영역이 보임"; fi
      limit=0.4
    done
    sleep 1 # 다시 확인하는 간격(3초)을 넘겨서도 느려지지 않아야 한다.
  done
}
with_recommendation() {
  for _ in $(seq 50); do expect 200 /products/mug-white; grep -qF "$title" "$tmp/body" && break; sleep 0.2; done
  expect 200 /products/mug-white "$title"
  expect 200 /cart "$title"
}
with_recommendation
docker pause "$rec" >/dev/null
without_recommendation
docker unpause "$rec" >/dev/null
with_recommendation
docker stop -t 1 "$rec" >/dev/null
without_recommendation
docker start "$rec" >/dev/null
with_recommendation

# grep -q는 먼저 끝나 docker logs를 SIGPIPE로 실패시킬 수 있어 파일로 받는다.
docker logs "$web" >"$tmp/log" 2>&1
grep -qF '"version":"test-sha"' "$tmp/log" || fail "버전 기록"
grep -qF '"trace_id":"' "$tmp/log" || fail "trace_id 로그"
grep -qF '"level":"WARN","msg":"recommendation request failed"' "$tmp/log" || fail "추천 실패 로그"
for secret in "$email" "shopper-$$" "$password" "$token" "$guest" "$session" "$buyer" 203.0.113.77; do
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
