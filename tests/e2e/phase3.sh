#!/usr/bin/env bash
# 3단계 구매 흐름 확인: phase3.sh <쇼핑몰 주소> <Grafana 주소>
#   개발: tests/e2e/phase3.sh http://127.0.0.1:8081 http://127.0.0.1:3001
#   운영: tests/e2e/phase3.sh http://127.0.0.1 http://127.0.0.1:3000
# 비회원 장바구니부터 주문 내역까지, 동시 주문, 거부되는 요청과 추적·로그의 개인정보를 확인한다. 1분 안에 끝난다.
# 동시 주문은 ROUNDS번 반복한다(기본 1).
# 쇼핑몰이 이 컴퓨터의 Compose로 떠 있어야 한다. 실패로 끝나도 이번에 만든 계정, 주문, 장바구니만 지운다.
# 가입 제한(IP마다 1시간에 30회)에 두 번 세어진다. phase2.sh의 두 번과 합쳐진다.
# 준비, 요청, 추적·로그 확인은 lib.sh에 있다.
# shellcheck disable=SC2154 # shop, tmp, project 등은 lib.sh가 정한다.
set -euo pipefail

rounds=${ROUNDS:-1}
[[ $rounds =~ ^[1-9][0-9]{0,3}$ ]] || { echo "ROUNDS는 1 이상의 숫자여야 함" >&2; exit 2; }
# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

run=$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')
secret=$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')
email=e2e-$run@test.invalid
other_email=e2e-$run-other@test.invalid
emails="'$email', '$other_email'"

# --- 정리
redis=$(service_container redis)
redis_do() { timeout 10 docker exec "$redis" redis-cli -e "$@"; }
ready='' cleaned='' users=() deleted_users=0 deleted_orders=0 deleted_carts=0
guest_key() { printf 'cart:guest:%s' "$(sha256sum | cut -d ' ' -f 1)"; }
quoted() { local list; printf -v list "'%s'," "$@"; echo "${list%,}"; }
# 이번에 만든 이메일의 회원, 그 회원의 주문과 장바구니, 이번에 받은 비회원 쿠키의 장바구니만 지운다.
# 계정은 마지막에 지운다. 중간에 실패해도 이메일로 다시 찾을 수 있다.
delete_all() {
  local found id token n keys=()
  found=$(sql user_db <<<"SELECT id FROM users WHERE email IN ($emails);") || return 1
  for id in $found; do
    [[ $id =~ ^[0-9a-f-]{36}$ ]] || return 1
    [[ " ${users[*]} " == *" $id "* ]] || users+=("$id")
  done
  for id in "${users[@]}"; do keys+=("cart:user:$id" "cart:orders:$id"); done
  # 응답을 받다가 끊겼어도 헤더 파일에는 쿠키가 남아 있다.
  while IFS= read -r token; do
    keys+=("$(printf %s "$token" | guest_key)")
  done < <(find "$tmp" -name '*.head' -exec sed -n 's/^set-cookie: cart=\([A-Za-z0-9_-]\{43\}\);.*/\1/Ip' {} + | sort -u)
  if ((${#users[@]})); then
    n=$(sql order_db <<SQL
BEGIN;
DELETE FROM order_items WHERE order_id IN (SELECT id FROM orders WHERE user_id IN ($(quoted "${users[@]}")));
WITH d AS (DELETE FROM orders WHERE user_id IN ($(quoted "${users[@]}")) RETURNING 1) SELECT count(*) FROM d;
COMMIT;
SQL
    ) || return 1
    deleted_orders=$((deleted_orders + n))
  fi
  if ((${#keys[@]})); then
    n=$(redis_do DEL "${keys[@]}") || return 1
    [[ $n =~ ^[0-9]+$ ]] || return 1
    deleted_carts=$((deleted_carts + n))
  fi
  n=$(sql user_db <<<"WITH d AS (DELETE FROM users WHERE email IN ($emails) RETURNING 1) SELECT count(*) FROM d;") || return 1
  deleted_users=$((deleted_users + n))
}
# shellcheck disable=SC2329 # lib.sh가 부른다.
clean_up() {
  local again=''
  [[ -n $ready && -z $cleaned ]] || return 0
  delete_all || again=1
  # 답을 받지 못한 가입과 주문은 조금 뒤에 저장될 수 있다. 서버의 제한 시간(5초)이 지난 뒤 한 번 더 지운다.
  if [[ -n $again || -f $tmp/unanswered ]]; then
    sleep 6
    delete_all || {
      echo "실패: 이번에 만든 데이터를 모두 지우지 못함. 직접 지우세요. 회원: $email, $other_email, 회원 ID: ${users[*]:-모름}" >&2
      return 1
    }
  fi
  echo "정리: 이번에 만든 계정 $deleted_users개, 주문 $deleted_orders개, 장바구니 키 $deleted_carts개를 지움" >&2
}
# 지울 곳을 쓸 수 없으면 데이터를 만들기 전에 멈춘다.
[[ $(sql user_db <<<"SELECT count(*) FROM users WHERE email IN ($emails);") == 0 ]] || fail "회원 DB를 조회하지 못함"
sql order_db <<<"SELECT count(*) FROM orders, order_items WHERE false;" >/dev/null || fail "주문 DB를 조회하지 못함"
[[ $(redis_do PING) == PONG ]] || fail "Redis에 접속하지 못함"
ready=1

# --- 화면 읽기
# bill <이름>: 화면의 상품과 합계를 "이름|단가|수량|소계" 줄과 "합계|금액" 줄로 출력한다. 빈 장바구니는 아무것도 없다.
cat >"$tmp/bill.py" <<'PY'
import html, re, sys

page = open(sys.argv[1], encoding="utf-8").read()
text = lambda s: html.unescape(re.sub(r"<[^>]+>", "", s)).strip()
won = lambda s: int(re.fullmatch(r"([\d,]+)원", text(s))[1].replace(",", ""))
lines = re.search(r'<ul class="lines">(.*?)</ul>', page, re.S)
if lines:
    for item in re.findall(r"<li\b.*?</li>", lines[1], re.S):
        name = re.search(r'<p class="name">(.*?)</p>', item, re.S)[1]
        unit = text(re.search(r'<p class="unit">(.*?)</p>', item, re.S)[1])
        quantity = re.search(r'type="number" name="quantity" value="(\d+)"', item)
        if quantity:
            price, n = won(unit), quantity[1]
        else:
            price, n = re.fullmatch(r"([\d,]+원) × (\d+)개", unit).groups()
            price = won(price)
        print(text(name), price, n, won(re.search(r'<p class="price">(.*?)</p>', item, re.S)[1]), sep="|")
    print("합계", won(re.search(r'<dt>합계</dt><dd class="price">(.*?)</dd>', page, re.S)[1]), sep="|")
PY
bill() { python3 "$tmp/bill.py" "$tmp/$1.body"; }
# expected_bill <상품>:<수량>...: 상품 상세 화면의 이름과 단가로 계산한다.
expected_bill() {
  local item name price n total=0
  for item in "$@"; do
    n=${item#*:}
    IFS='|' read -r name price <"$tmp/product-${item%:*}"
    echo "$name|$price|$n|$((price * n))"
    total=$((total + price * n))
  done
  [[ $# -eq 0 ]] || echo "합계|$total"
}
# same_bill <이름> <상품>:<수량>...
same_bill() {
  local name=$1 shown
  shift
  shown=$(bill "$name") || fail "$name: 화면을 읽지 못함"
  [[ $shown == "$(expected_bill "$@")" ]] || fail "$name: 상품이나 금액이 다름: ${shown//$'\n'/, } (기대: $*)"
}
hidden() { sed -n "s/.*<input type=\"hidden\" name=\"$2\" value=\"\([^\"]*\)\">.*/\1/p" "$tmp/$1.body"; }
# checkout_form <이름>: 주문 화면을 열어 숨은 칸을 key와 total에 넣는다.
checkout_form() {
  req "$1" /checkout "${member[@]}"
  expect "$1" 200
  key=$(hidden "$1" idempotency_key) total=$(hidden "$1" expected_total)
  [[ $key =~ ^[0-9a-f-]{36}$ && $total =~ ^[0-9]+$ ]] || fail "$1: 주문 화면에 키나 합계가 없음"
}
# place <이름> <키> <합계>
place() { req "$1" /orders "${member[@]}" -d "idempotency_key=$2" -d "expected_total=$3"; }
# add <이름> <상품> <수량> [curl 인자...]
add() {
  local name=$1 id=$2 n=$3
  shift 3
  req "$name" /cart/items -d "product_id=$id" -d "quantity=$n" "$@"
}
# goes_to <이름> <주소>
goes_to() {
  expect "$1" 303
  [[ $(header "$1" location) == "$2" ]] || fail "$1: $2(으)로 이동하지 않음: $(header "$1" location)"
}
private_page() { [[ $(header "$1" cache-control) == no-store ]] || fail "$1: no-store가 아님"; }
order_count() { sql order_db <<<"SELECT count(*) FROM orders WHERE user_id = '$user_id';"; }

printf '%s' "$email" >"$tmp/email"
printf '%s' "$other_email" >"$tmp/email-other"
printf '%s' "$secret" >"$tmp/password"
guest=(-b "$tmp/jar" -c "$tmp/jar")

load_product() {
  local id=$1 name price
  req "detail-$id" "/products/$id"
  expect "detail-$id" 200
  name=$(sed -n 's/^<h1>\(.*\)<\/h1>$/\1/p' "$tmp/detail-$id.body")
  price=$(sed -n 's/^<p class="price">\([0-9,]*\)원<\/p>$/\1/p' "$tmp/detail-$id.body")
  [[ -n $name && -n $price ]] || fail "$id: 상세 화면에 이름이나 가격이 없음"
  echo "$name|${price//,/}" >"$tmp/product-$id"
}
for id in mug-white wood-tray paper-notebook; do load_product "$id"; done

# --- 비회원 장바구니
req guest-empty /cart
expect guest-empty 200
no_cookie guest-empty
private_page guest-empty
{ has guest-empty '장바구니가 비어 있습니다' && [[ -z $(bill guest-empty) ]]; } || fail "담은 적이 없는데 장바구니가 비어 있지 않음"
# 쿠키를 받아야 장바구니를 지울 수 있으므로, 이 요청은 중단 신호가 와도 끝까지 받는다.
(trap '' HUP INT TERM; add guest-add mug-white 2 "${guest[@]}")
goes_to guest-add /cart
token_cookie guest-add cart guest.token
add guest-add-2 paper-notebook 1 "${guest[@]}"
add guest-add-3 wood-tray 1 "${guest[@]}"
add guest-add-4 mug-white 1 "${guest[@]}"
for name in guest-add-{2,3,4}; do
  goes_to "$name" /cart
  token_cookie "$name" cart "$name.token"
  cmp -s "$tmp/guest.token" "$tmp/$name.token" || fail "$name: 담을 때마다 장바구니 토큰이 바뀜"
done
req guest-cart /cart "${guest[@]}"
expect guest-cart 200
no_cookie guest-cart
private_page guest-cart
same_bill guest-cart mug-white:3 paper-notebook:1 wood-tray:1
guest_key=$(guest_key <"$tmp/guest.token")
ttl=$(redis_do TTL "$guest_key")
((ttl > 604800 - 60 && ttl <= 604800)) || fail "$project의 Redis에 비회원 장바구니가 없거나 만료가 7일이 아님"
ok "비회원: 담기, 같은 상품 더하기, 쿠키 속성, 금액, 7일 만료"

req guest-checkout /checkout "${guest[@]}"
goes_to guest-checkout '/login?next=%2Fcheckout'
req guest-order /orders "${guest[@]}" -d "idempotency_key=00000000-0000-4000-8000-000000000000" -d expected_total=0
goes_to guest-order '/login?next=%2Fcheckout'
req guest-orders /orders "${guest[@]}"
goes_to guest-orders '/login?next=%2Forders'
ok "비회원의 주문과 내역: 로그인 화면으로 이동"

# --- 가입하며 합치기
submit signup /signup email password "${guest[@]}" --data-urlencode next=/checkout
goes_to signup /checkout
token_cookie signup session signup.token
grep -qi '^set-cookie: cart=;.*Max-Age=0' "$tmp/signup.head" || fail "합친 뒤에도 비회원 장바구니 쿠키를 지우지 않음"
member=(-b "$tmp/jar") # 이제부터 쿠키가 바뀌지 않아야 한다.
user_id=$(sql user_db <<<"SELECT id FROM users WHERE email = '$email';")
[[ $user_id =~ ^[0-9a-f-]{36}$ ]] || fail "$project의 회원 DB에 가입한 계정이 없음"
req member-cart /cart "${member[@]}"
expect member-cart 200
no_cookie member-cart
same_bill member-cart mug-white:3 paper-notebook:1 wood-tray:1
[[ $(redis_do EXISTS "$guest_key") == 0 ]] || fail "합친 뒤에도 비회원 장바구니가 남음"
[[ $(redis_do TTL "cart:user:$user_id") == -1 ]] || fail "회원 장바구니가 없거나 만료 시간이 있음"
ok "가입: 비회원 장바구니를 합치고 쿠키와 비회원 장바구니를 지움"

# --- 수량 변경, 빼기
req quantity /cart/items/mug-white "${member[@]}" -d quantity=5
goes_to quantity /cart
req remove /cart/items/paper-notebook "${member[@]}" -d quantity=0
goes_to remove /cart
req changed-cart /cart "${member[@]}"
same_bill changed-cart mug-white:5 wood-tray:1
ok "수량 변경과 빼기"

# --- 조작한 합계는 주문하지 않고 새 합계와 새 키를 보여준다.
checkout_form checkout
private_page checkout
same_bill checkout mug-white:5 wood-tray:1
[[ "합계|$total" == "$(bill checkout | tail -n 1)" ]] || fail "보여준 합계와 보내는 합계가 다름"
place tampered "$key" 1
expect tampered 409
has tampered '가격이나 장바구니가 바뀌었습니다' || fail "합계가 다를 때의 안내가 없음"
same_bill tampered mug-white:5 wood-tray:1
[[ $(hidden tampered expected_total) == "$total" && $(hidden tampered idempotency_key) =~ ^[0-9a-f-]{36}$ && $(hidden tampered idempotency_key) != "$key" ]] ||
  fail "합계가 다를 때 새 합계와 새 키를 주지 않음"
[[ $(order_count) == 0 ]] || fail "합계를 조작했는데 주문이 생김"
ok "조작한 합계: 409, 주문하지 않음"

# --- 주문 → 장바구니 비워짐 → 내역과 상세
key=$(hidden tampered idempotency_key)
place order "$key" "$total"
expect order 303
order_url=$(header order location)
[[ $order_url =~ ^/orders/[0-9a-f-]{36}$ ]] || fail "주문한 뒤 주문 상세로 이동하지 않음"
order_id=${order_url#/orders/}
req after-order /cart "${member[@]}"
expect after-order 200
[[ -z $(bill after-order) ]] || fail "주문한 뒤에도 장바구니에 상품이 남음"
req detail "$order_url" "${member[@]}"
expect detail 200
private_page detail
same_bill detail mug-white:5 wood-tray:1
{ has detail '주문 접수' && has detail "$order_id"; } || fail "주문 상세에 상태나 주문 번호가 없음"
req history /orders "${member[@]}"
expect history 200
private_page history
[[ $(grep -c 'href="/orders/' "$tmp/history.body") == 1 ]] || fail "주문 내역이 1건이 아님"
shown=$(sed -n 's/^<span class="price">\([0-9,]*\)원<\/span>$/\1/p' "$tmp/history.body")
{ has history "href=\"$order_url\"" && [[ ${shown//,/} == "$total" ]]; } || fail "주문 내역의 금액이 다름"
saved=$(sql order_db <<<"SELECT o.total_krw, sum(i.unit_price_krw * i.quantity), sum(i.quantity), o.cart_cleared_at IS NOT NULL
  FROM orders o JOIN order_items i ON i.order_id = o.id WHERE o.id = '$order_id' AND o.user_id = '$user_id' GROUP BY o.id;")
[[ $saved == "$total|$total|6|t" ]] || fail "$project의 주문 DB에 저장한 금액이나 수량이 다름: $saved"
ok "주문: 장바구니가 비고 내역, 상세, DB의 금액이 같음"

# --- 같은 키로 다시 보내기. 그사이 담은 상품은 그대로 남아야 한다.
add add-later wood-tray 2 "${member[@]}"
goes_to add-later /cart
place replay "$key" "$total"
goes_to replay "$order_url"
[[ $(order_count) == 1 ]] || fail "같은 키로 다시 보내 주문이 늘어남"
req after-replay /cart "${member[@]}"
same_bill after-replay wood-tray:2
ok "같은 키로 다시 보내기: 같은 주문, 새로 담은 상품은 그대로"

# --- 거부되는 요청
check_stranger() {
  submit other-signup /signup email-other password -c "$tmp/jar-other"
  goes_to other-signup /products
  token_cookie other-signup session other.token
  req stranger "$order_url" -b "$tmp/jar-other"
  req missing /orders/00000000-0000-4000-8000-000000000000 -b "$tmp/jar-other"
  expect stranger 404
  expect missing 404
  cmp -s "$tmp/stranger.body" "$tmp/missing.body" || fail "다른 회원의 주문과 없는 주문의 화면이 다름"
  req other-history /orders -b "$tmp/jar-other"
  expect other-history 200
  ! has other-history 'href="/orders/' || fail "다른 회원의 내역에 주문이 보임"
  ok "다른 회원: 주문 상세 404, 내역에 없음"
}
check_cross_origin() {
  local i name
  for i in 0 1; do
    add "cross-add-$i" mug-white 1 "${member[@]}" -H "${cross_origin[i]}"
    add "cross-guest-$i" mug-white 1 -H "${cross_origin[i]}"
    req "cross-set-$i" /cart/items/wood-tray "${member[@]}" -d quantity=0 -H "${cross_origin[i]}"
    req "cross-order-$i" /orders "${member[@]}" -d "idempotency_key=$cross_key" -d "expected_total=$cross_total" -H "${cross_origin[i]}"
    for name in cross-{add,guest,set,order}-"$i"; do
      expect "$name" 403
      no_cookie "$name"
    done
  done
  ok "다른 출처의 담기, 수량 변경, 주문: 403"
}
checkout_form cross-checkout # 출처만 빼면 주문이 되는 값으로 보낸다.
cross_key=$key cross_total=$total
all check_stranger check_cross_origin
req after-cross /cart "${member[@]}"
same_bill after-cross wood-tray:2
[[ $(order_count) == 1 ]] || fail "다른 출처의 요청으로 주문이 생김"
req empty /cart/items/wood-tray "${member[@]}" -d quantity=0
goes_to empty /cart
ok "거부한 요청 뒤에도 장바구니와 주문이 그대로임"

# --- 동시 주문. 실제 cart, order와 함께 확인한다.
tabs=10
# submit_all <이름> [상품]: 키 파일의 줄마다 주문을 동시에 보낸다. 상품을 주면 그사이 다른 탭에서 1개 담는다.
submit_all() {
  local prefix=$1 i=0 key pids=() failed=''
  while IFS= read -r key; do
    i=$((i + 1))
    place "$prefix-$i" "$key" "$total" &
    pids+=($!)
  done <"$tmp/keys"
  if [[ $# -gt 1 ]]; then
    add "$prefix-add" "$2" 1 "${member[@]}" &
    pids+=($!)
  fi
  for i in "${pids[@]}"; do wait "$i" || failed=1; done
  [[ -z $failed ]] || exit 1
}
# answers <이름>: 주문 응답을 "상태 코드 이동할 주소"별로 센다.
answers() {
  local i
  for ((i = 1; i <= tabs; i++)); do echo "$(<"$tmp/$1-$i.code") $(header "$1-$i" location)"; done | sort | uniq -c | sed 's/^ *//; s/ *$//'
}
race() {
  local before shown i result
  # 같은 화면을 여러 번 제출한다.
  before=$(order_count)
  add race-add mug-white 2 "${member[@]}"
  goes_to race-add /cart
  checkout_form race-checkout
  for ((i = 0; i < tabs; i++)); do echo "$key"; done >"$tmp/keys"
  submit_all same
  result=$(answers same)
  [[ $result =~ ^$tabs\ 303\ /orders/[0-9a-f-]{36}$ ]] || fail "같은 화면을 동시에 제출한 응답이 같은 주문이 아님: ${result//$'\n'/, }"
  [[ $(order_count) == $((before + 1)) ]] || fail "같은 화면을 동시에 제출해 주문이 1개가 아님"
  req race-cart /cart "${member[@]}"
  [[ -z $(bill race-cart) ]] || fail "같은 화면을 동시에 제출한 뒤 장바구니가 비지 않음"

  # 여러 탭에서 연 주문 화면을 함께 제출한다. 키가 서로 다르다.
  add race-add mug-white 2 "${member[@]}"
  goes_to race-add /cart
  for ((i = 0; i < tabs; i++)); do
    checkout_form race-checkout
    echo "$key"
  done >"$tmp/keys"
  [[ $(sort -u "$tmp/keys" | wc -l) == "$tabs" ]] || fail "주문 화면을 열 때마다 새 키를 주지 않음"
  submit_all tabs
  result=$(answers tabs)
  [[ $result =~ ^$((tabs - 1))\ 303\ /cart$'\n'1\ 303\ /orders/[0-9a-f-]{36}$ ]] || fail "여러 탭에서 동시에 주문한 응답이 다름: ${result//$'\n'/, }"
  [[ $(order_count) == $((before + 2)) ]] || fail "여러 탭에서 동시에 주문해 주문이 1개가 아님"
  req race-cart /cart "${member[@]}"
  [[ -z $(bill race-cart) ]] || fail "여러 탭에서 동시에 주문한 뒤 장바구니가 비지 않음"

  # 주문하는 사이 다른 탭에서 담는다. 먼저 담겼으면 합계가 달라 주문하지 않고, 아니면 주문하고 새 상품만 남는다.
  add race-add mug-white 2 "${member[@]}"
  goes_to race-add /cart
  checkout_form race-checkout
  for ((i = 0; i < tabs; i++)); do echo "$key"; done >"$tmp/keys"
  submit_all mixed wood-tray
  goes_to mixed-add /cart
  result=$(answers mixed)
  req race-cart /cart "${member[@]}"
  shown=$(order_count)
  if [[ $result =~ ^$tabs\ 303\ /orders/[0-9a-f-]{36}$ && $shown == $((before + 3)) ]]; then
    same_bill race-cart wood-tray:1
    ((ordered += 1))
  elif [[ $result == "$tabs 409" && $shown == $((before + 2)) ]]; then
    same_bill race-cart mug-white:2 wood-tray:1
    ((refused += 1))
  else
    fail "주문하는 사이 담았을 때의 응답이나 주문 수가 다름: ${result//$'\n'/, }, 주문 $((shown - before - 2))개"
  fi
  for i in mug-white wood-tray; do
    req race-empty "/cart/items/$i" "${member[@]}" -d quantity=0
    goes_to race-empty /cart
  done
}
ordered=0 refused=0
race
ok "동시 주문 $tabs개: 같은 화면과 여러 탭 모두 주문 1개, 그사이 담은 상품은 남음"

# --- 추적과 로그
secret_value 이메일 "e2e-$run"
secret_value 비밀번호 "$secret"
secret_value "세션 토큰" "$(<"$tmp/signup.token")"
secret_value "다른 회원의 세션 토큰" "$(<"$tmp/other.token")"
secret_value "장바구니 토큰" "$(<"$tmp/guest.token")"
for name in guest-add guest-add-{2,3,4}; do traced "$name" 'frontend>cart,frontend>productcatalog,!user,!order'; done
for name in guest-{checkout,order,orders} cross-{add,guest,set,order}-{0,1}; do traced "$name" frontend; done
traced signup 'frontend>user,frontend>cart,!order'
for name in quantity remove; do traced "$name" 'frontend>user,frontend>cart,!order'; done
traced checkout 'frontend>user,frontend>cart,frontend>productcatalog,!order'
# 장바구니 화면은 추천도 부른다.
traced guest-cart 'frontend>cart,frontend>productcatalog,frontend>recommendation>productcatalog,!user,!order'
for name in member-cart changed-cart; do traced "$name" 'frontend>user,frontend>cart,frontend>productcatalog,frontend>recommendation>productcatalog,!order'; done
traced order 'frontend>user,frontend>order,frontend>order>cart,frontend>order>productcatalog'
traced replay 'frontend>user,frontend>order,!cart,!productcatalog'
traced tampered 'frontend>user,frontend>order,frontend>cart,frontend>order>cart,frontend>productcatalog,frontend>order>productcatalog'
for name in detail history stranger missing other-history; do traced "$name" 'frontend>user,frontend>order,!cart,!productcatalog'; done
for ((i = 1; i <= tabs; i++)); do for name in same tabs mixed; do traced "$name-$i" 'frontend>user,frontend>order'; done; done
check_records "frontend → order → cart, productcatalog, DB" "같은 trace_id로 부른 서비스 모두" "이메일, 비밀번호, 세션과 장바구니 토큰"

# --- 동시 주문 반복
if ((rounds > 1)); then
  for ((round = 2; round <= rounds; round++)); do race; done
  ok "동시 주문 ${rounds}번 반복. 주문하는 사이 담았을 때 주문됨 $ordered번, 합계가 달라 거절 $refused번"
fi

# --- 정리
made=$(order_count)
delete_all || fail "이번에 만든 데이터 삭제 실패"
[[ $deleted_users == 2 && $deleted_orders == "$made" ]] || fail "지운 계정이 $deleted_users개(기대 2), 주문이 $deleted_orders개(기대 $made)"
[[ $(redis_do EXISTS "$guest_key" "cart:user:$user_id" "cart:orders:$user_id") == 0 ]] || fail "이번에 만든 장바구니가 남음"
cleaned=1
ok "정리: 이번에 만든 계정 2개, 주문 $made개와 장바구니만 지움"
echo "모든 확인 통과 (${SECONDS}초)"
