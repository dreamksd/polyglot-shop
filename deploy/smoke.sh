#!/usr/bin/env bash
# 배포 확인: smoke.sh <기본 URL>   예) deploy/smoke.sh http://127.0.0.1:8081
#            smoke.sh <기본 URL> <주소:포트>   URL의 도메인 대신 이 주소로 연결한다.
#              예) deploy/smoke.sh https://shop.example.com 127.0.0.1:443
# 30초(SMOKE_TIMEOUT으로 변경) 안에 /healthz가 200이고 /products에 상품이 보이면 0, 아니면 1로 끝난다.
set -euo pipefail

[[ ($# -eq 1 || $# -eq 2) && $1 == http*://* ]] || { echo "사용법: $0 <기본 URL> [주소:포트]" >&2; exit 2; }
base=${1%/}
connect=(${2:+--connect-to "::$2"})
deadline=$((SECONDS + ${SMOKE_TIMEOUT:-30}))

# check <경로> [본문에 있어야 할 글자]. 통과하지 못하면 이유를 reason에 남긴다.
check() {
  local left=$((deadline - SECONDS)) response code
  ((left > 0)) || return 1
  response=$(curl -sS -m "$((left < 5 ? left : 5))" "${connect[@]}" -w '\n%{http_code}' "$base$1" 2>&1) || {
    reason="$1 접속 실패"
    return 1
  }
  code=${response##*$'\n'}
  [[ $code == 200 ]] || { reason="$1 응답 $code"; return 1; }
  [[ $response == *"${2:-}"* ]] || { reason="$1에 $2 없음"; return 1; }
}

reason="시간 초과"
until check /healthz && check /products data-product-id; do
  if ((SECONDS >= deadline)); then
    echo "smoke 실패: $reason" >&2
    exit 1
  fi
  sleep 0.5
done
echo "smoke 통과: $base"
