#!/usr/bin/env bash
# 개발 환경: dev.sh up   이미지를 빌드해 http://127.0.0.1:8081 에서 실행한다.
#            dev.sh down 컨테이너를 지운다. 데이터 볼륨은 남는다.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

project=polyglot-shop-dev
export FRONTEND_IMAGE=$project/frontend:dev PRODUCTCATALOG_IMAGE=$project/productcatalog:dev USER_IMAGE=$project/user:dev
export CART_IMAGE=$project/cart:dev ORDER_IMAGE=$project/order:dev
export RECOMMENDATION_IMAGE=$project/recommendation:dev LOADGENERATOR_IMAGE=$project/loadgenerator:dev

files=(-f deploy/compose.yaml)
[[ ! -f observability/compose.yaml ]] || files+=(-f observability/compose.yaml)
files+=(-f deploy/compose.dev.yaml)
compose() { docker compose --project-directory . -p "$project" "${files[@]}" "$@"; }

# .env.example의 빈 비밀번호를 무작위 값으로 채운다. 값은 화면에 보이지 않는다.
create_env() {
  if docker volume inspect "${project}_postgres-data" >/dev/null 2>&1; then
    echo ".env가 없는데 이전 DB 볼륨(${project}_postgres-data)이 남아 있습니다." >&2
    echo "새 비밀번호로는 접속할 수 없으니 이전 .env를 되돌리거나, 데이터가 필요 없으면 볼륨을 직접 지우세요." >&2
    exit 1
  fi
  local tmp
  tmp=$(mktemp .env.XXXXXX) # mktemp는 권한 600으로 만든다.
  trap 'rm -f "$tmp"' EXIT
  deploy/server/new-env.sh .env.example >"$tmp"
  mv "$tmp" .env
  trap - EXIT
  echo ".env를 만들었습니다."
}

case "${1:-}" in
  up)
    [[ -f .env ]] || create_env
    GIT_SHA=$(git rev-parse --verify -q HEAD 2>/dev/null || echo dev)
    export GIT_SHA
    # 설정 파일이 바뀐 서비스만 다시 만들어지게 한다.
    hashes=$(deploy/config-hash.sh .)
    while IFS= read -r line; do export "${line?}"; done <<<"$hashes"
    # 메모리를 아끼려고 한 번에 하나씩 빌드한다.
    for service in productcatalog user cart order recommendation loadgenerator frontend; do compose build "$service"; done
    if ! compose up -d --no-build --remove-orphans --wait --wait-timeout 180; then
      compose ps -a
      echo "시작 실패. 로그: docker logs $project-<서비스>-1" >&2
      exit 1
    fi
    echo "실행 중: http://127.0.0.1:8081 (Grafana: http://127.0.0.1:3001)"
    ;;
  down)
    # 프로젝트 이름만으로 찾으므로 .env가 없어도 동작한다.
    docker compose -p "$project" down
    ;;
  *)
    echo "사용법: $0 up|down" >&2
    exit 2
    ;;
esac
