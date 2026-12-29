#!/usr/bin/env bash
# 4단계 추천과 새 대시보드 확인: phase4.sh <쇼핑몰 주소> <Grafana 주소>
#   개발: tests/e2e/phase4.sh http://127.0.0.1:8081 http://127.0.0.1:3001
#   운영: tests/e2e/phase4.sh http://127.0.0.1 http://127.0.0.1:3000
# 상품 상세와 장바구니의 추천, 추천 요청의 추적·로그, 쇼핑 현황과 Redis 대시보드를 확인한다. 1분 안에 끝난다.
# 쇼핑몰이 이 컴퓨터의 Compose로 떠 있어야 한다. 가입하지 않으므로 가입 제한에 세어지지 않는다.
# 실패로 끝나도 이번에 만든 비회원 장바구니만 지운다.
# 준비, 요청, 추적·로그 확인은 lib.sh에 있다.
# shellcheck disable=SC2154 # shop, tmp, project 등은 lib.sh가 정한다.
set -euo pipefail

# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# --- 정리
redis=$(service_container redis)
redis_do() { timeout 10 docker exec "$redis" redis-cli -e "$@"; }
ready=''
# shellcheck disable=SC2329 # lib.sh가 부른다.
clean_up() {
  local token n keys=()
  [[ -n $ready ]] || return 0
  # 답을 받지 못한 담기는 조금 뒤에 저장될 수 있다.
  [[ ! -f $tmp/unanswered ]] || sleep 6
  while IFS= read -r token; do
    keys+=("cart:guest:$(printf %s "$token" | sha256sum | cut -d ' ' -f 1)")
  done < <(find "$tmp" -name '*.head' -exec sed -n 's/^set-cookie: cart=\([A-Za-z0-9_-]\{43\}\);.*/\1/Ip' {} + | sort -u)
  ((${#keys[@]})) || return 0
  n=$(redis_do DEL "${keys[@]}") || { echo "실패: 이번에 만든 비회원 장바구니를 지우지 못함. 7일 뒤 만료됨" >&2; return 1; }
  echo "정리: 이번에 만든 비회원 장바구니 $n개를 지움" >&2
}
[[ $(redis_do PING) == PONG ]] || fail "Redis에 접속하지 못함"
ready=1

# --- 상품 분류
sql catalog_db <<<"SELECT id, category FROM products;" >"$tmp/categories"
# category <상품>
category() { sed -n "s/^$1|//p" "$tmp/categories"; }
# mates <상품>: 분류가 같은 다른 상품 수
mates() { awk -F '|' -v id="$1" '{ c[$1] = $2 } END { for (p in c) n += p != id && c[p] == c[id]; print n + 0 }' "$tmp/categories"; }

# --- 추천 영역
section() { sed -n '/<section class="recommended"/,/<\/section>/p' "$tmp/$1.body"; }
recommended() { section "$1" | sed -n 's/.*<li data-product-id="\([^"]*\)".*/\1/p'; }
# show <이름> <경로> [curl 인자...]. 바쁘면 추천이 제한 시간(0.5초)을 넘겨 정상적으로 숨겨질 수 있으므로 몇 번 다시 연다.
show() {
  local name=$1 try
  for try in 1 2 3 4; do
    req "$@"
    expect "$name" 200
    [[ -z $(recommended "$name") ]] || return 0
    ((try == 4)) || { echo "알림: $name: 추천이 없어 다시 엶" >&2; sleep 4; }
  done
  fail "$name: 추천 영역이 없음"
}
# suggests <이름> <빠져야 하는 상품...>: 서로 다른 상품 4개이고 상품 카드에 이름과 가격이 있다.
suggests() {
  local name=$1 shown id
  shift
  shown=$(recommended "$name")
  [[ $(section "$name") == *'함께 보면 좋은 상품'* ]] || fail "$name: 추천 제목이 없음"
  [[ $(sort -u <<<"$shown" | wc -l) == 4 && $(wc -l <<<"$shown") == 4 ]] || fail "$name: 추천이 서로 다른 상품 4개가 아님: ${shown//$'\n'/ }"
  [[ $(section "$name" | grep -c '<span class="name">[^<]\+</span><span class="price">[0-9,]\+원</span>') == 4 ]] || fail "$name: 추천 상품에 이름이나 가격이 없음"
  for id in $shown; do
    [[ -n $(category "$id") ]] || fail "$name: 없는 상품을 추천함: $id"
    [[ " $* " != *" $id "* ]] || fail "$name: 빠져야 할 $id을(를) 추천함"
  done
}

guest=(-b "$tmp/jar" -c "$tmp/jar")
show detail /products/mug-white
suggests detail mug-white
first=$(mates mug-white)
((first < 4)) || first=4
i=0
for id in $(recommended detail); do
  i=$((i + 1))
  ((i > first)) || [[ $(category "$id") == "$(category mug-white)" ]] || fail "detail: 분류가 같은 상품보다 $id이(가) 먼저 나옴"
done
ok "상품 상세: 추천 4개, 보고 있는 상품은 빠지고 같은 분류가 먼저"

show empty-cart /cart
suggests empty-cart
# 쿠키를 받아야 장바구니를 지울 수 있으므로, 이 요청은 중단 신호가 와도 끝까지 받는다.
(trap '' HUP INT TERM; req add-1 /cart/items -d product_id=mug-white -d quantity=1 "${guest[@]}")
expect add-1 303
token_cookie add-1 cart guest.token
for id in glass-tumbler wood-tray; do
  req "add-$id" /cart/items -d "product_id=$id" -d quantity=1 "${guest[@]}"
  expect "add-$id" 303
done
show cart /cart "${guest[@]}"
suggests cart mug-white glass-tumbler wood-tray
ok "장바구니: 비어 있을 때와 3종류를 담았을 때 추천 4개, 담은 상품은 빠짐"

req missing /products/none
expect missing 404
[[ -z $(section missing) ]] || fail "없는 상품의 안내 화면에 추천이 있음"
ok "없는 상품: 404, 추천 없음"

# --- 새 대시보드
# dashboard <uid> <제목> <패널 제목...>
dashboard() {
  local uid=$1
  api "/api/dashboards/uid/$uid" >"$tmp/dashboard" || fail "$uid 대시보드가 없음"
  python3 - "$tmp/dashboard" "${@:2}" <<'PY' || fail "$uid 대시보드의 제목이나 패널이 다름"
import json, sys

dashboard = json.load(open(sys.argv[1]))["dashboard"]
panels = {p["title"] for p in dashboard["panels"] if p.get("targets")}
missing = set(sys.argv[3:]) - panels
if dashboard["title"] != sys.argv[2] or missing:
    sys.exit(f"제목: {dashboard['title']}, 없는 패널: {sorted(missing)}")
PY
}
dashboard shop '쇼핑 현황' 가입 담기 주문 '결과별 주문' '배포 기록'
dashboard redis Redis 상태 '메모리와 한도' '키 수' '지워진 키' '초당 명령'
ok "대시보드: 쇼핑 현황, Redis"

# --- 추적과 로그
secret_value "장바구니 토큰" "$(<"$tmp/guest.token")"
traced detail 'frontend>productcatalog,frontend>recommendation>productcatalog,!user,!order'
traced empty-cart 'frontend>recommendation>productcatalog,!user,!order'
traced cart 'frontend>cart,frontend>productcatalog,frontend>recommendation>productcatalog,!user,!order'
check_records "frontend → recommendation → productcatalog → DB" "같은 trace_id로 부른 서비스 모두" "장바구니 토큰"
echo "모든 확인 통과 (${SECONDS}초)"
