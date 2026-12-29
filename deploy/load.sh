#!/usr/bin/env bash
# 가상 트래픽을 실행하고, 끝나면 만든 계정과 주문을 지운다.
#   load.sh prod|dev run     정해진 시간 동안 쇼핑한다. 끝나거나 Ctrl+C로 멈추면 clean까지 한다.
#   load.sh prod|dev stop    실행 중인 가상 트래픽을 멈추고 clean을 한다.
#   load.sh prod|dev clean   앞선 실행이 남긴 계정, 주문, 장바구니를 지운다.
# prod는 이 서버의 운영(~/polyglot-shop-deploy/live), dev는 deploy/dev.sh로 띄운 개발 환경이다.
# 사용자 수와 시간은 LOAD_USERS, LOAD_MEMBERS, LOAD_DURATION_SECONDS로 바꾼다. 예) LOAD_USERS=30 load.sh dev run
# run의 종료 코드: 0 정상, 1 실패율 초과나 실행 오류, 2 잘못된 설정
set -euo pipefail

# 실제 회원을 지우지 않도록 loadgenerator가 만드는 형식과 정확히 같은 이메일만 고른다.
load_email='^load-[a-z0-9]{1,16}-[0-9]+@test\.invalid$'
min_memory_mb=700
meminfo=${LOAD_MEMINFO:-/proc/meminfo} # 시험할 때만 바꾼다.

die() { echo "$*" >&2 || true; exit 1; }
usage() { echo "사용법: load.sh prod|dev run|stop|clean" >&2; exit 2; }

[[ $# -eq 2 ]] || usage
case $1 in
  prod)
    project=${LOAD_PROJECT:-polyglot-shop} # 시험할 때만 바꾼다.
    root=$HOME/polyglot-shop-deploy
    dir=$root/live
    files=(-f "$dir/deploy/compose.yaml")
    env_files=(--env-file "$root/.env" --env-file "$dir/release.env")
    ;;
  dev)
    project=polyglot-shop-dev
    dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
    files=(-f "$dir/deploy/compose.yaml" -f "$dir/observability/compose.yaml" -f "$dir/deploy/compose.dev.yaml")
    env_files=(--env-file "$dir/.env")
    for dockerfile in "$dir"/services/*/Dockerfile; do
      service=$(basename "$(dirname "$dockerfile")")
      export "${service^^}_IMAGE=$project/$service:dev"
    done
    ;;
  *) usage ;;
esac
name=$project-loadgenerator # 이름이 같으면 만들지 못하므로 한 번에 하나만 실행된다.

# prod의 files에는 모니터링이 없다. 그대로 두면 모니터링을 지우라는 안내(--remove-orphans)가 나온다.
compose() { COMPOSE_IGNORE_ORPHANS=true docker compose --progress quiet -p "$project" --project-directory "$dir" "${env_files[@]}" "${files[@]}" "$@"; }

# container <서비스>. 실행 중인 컨테이너 ID
container() {
  docker ps -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.service=$1" \
    --filter label=com.docker.compose.oneoff=False | head -n 1
}
# load_container [docker ps 옵션]. 끝난 뒤에도 clean이 성공할 때까지 남아 있어 지울 것이 있다는 표시가 된다.
load_container() { docker ps -q --filter "label=com.docker.compose.project=$project" --filter "name=^$name\$" "$@"; }

# sql <DB>. 표준 입력의 SQL을 실행한다. 실패해도 DB 로그에 SQL을 남기지 않는다.
sql() {
  { echo 'SET log_min_error_statement = panic;'; cat; } |
    timeout 60 docker exec -i "$postgres" psql -XqtA -v ON_ERROR_STOP=1 -U postgres -d "$1"
}
redis() { timeout 60 docker exec "$redis" redis-cli -e "$@"; }

# 지울 수 없는 상태에서 데이터를 만들지 않게 먼저 확인한다.
find_stores() {
  postgres=$(container postgres) redis=$(container redis)
  [[ -n $postgres && -n $redis ]] || die "$project의 PostgreSQL이나 Redis가 실행 중이 아님"
  [[ $(sql user_db <<<"SELECT count(*) FROM users WHERE false") == 0 &&
    $(sql order_db <<<"SELECT count(*) FROM orders, order_items WHERE false") == 0 && $(redis PING) == PONG ]] ||
    die "$project의 DB나 Redis를 조회하지 못함"
}

# 회원은 마지막에 지운다. 도중에 실패해도 이메일로 다시 찾아 이어서 지울 수 있다.
delete_data() {
  local found id list='' keys=() users=0 orders=0 carts=0 n
  local condition="email COLLATE \"C\" ~ '$load_email'"
  found=$(sql user_db <<<"SELECT id FROM users WHERE $condition") || return 1
  for id in $found; do
    [[ $id =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || return 1
    list+="${list:+,}'$id'"
    keys+=("cart:user:$id" "cart:orders:$id")
  done
  if [[ -n $list ]]; then
    orders=$(sql order_db <<SQL
BEGIN;
DELETE FROM order_items WHERE order_id IN (SELECT id FROM orders WHERE user_id IN ($list));
WITH d AS (DELETE FROM orders WHERE user_id IN ($list) RETURNING 1) SELECT count(*) FROM d;
COMMIT;
SQL
    ) || return 1
    while ((${#keys[@]})); do
      n=$(redis DEL "${keys[@]:0:500}") && [[ $n =~ ^[0-9]+$ ]] || return 1
      carts=$((carts + n)) keys=("${keys[@]:500}")
    done
    users=$(sql user_db <<<"WITH d AS (DELETE FROM users WHERE id IN ($list) AND $condition RETURNING 1) SELECT count(*) FROM d") || return 1
  fi
  echo "정리: 가상 회원 $users명, 주문 $orders건, 장바구니 기록 $carts개를 지움" || true
}

# 멈춘 가상 트래픽의 데이터를 지운다.
clean() {
  local left
  left=$(load_container -a) || return 1
  # 강제로 끝났다면 답을 받지 못한 가입과 주문이 서버의 제한 시간(5초) 안에 저장될 수 있다.
  [[ -z $left ]] || sleep 6
  delete_data || return 1
  [[ -z $left ]] || docker rm -f "$left" >/dev/null 2>&1 || true # 배포가 먼저 지웠을 수 있다.
}
clean_or_die() { clean || die "가상 트래픽의 데이터를 모두 지우지 못함. 다시 실행하세요: $0 $target clean"; }

started=''
finish() {
  local code=$? id
  trap - EXIT
  trap '' HUP INT TERM
  set +e
  # 이번에 만든 컨테이너만 멈춘다. 다른 사람이 실행한 것은 건드리지 않는다.
  id=$(load_container -a --filter "label=polyglot-shop.load-run=$run_id")
  if [[ -n $id || -n $started ]]; then
    [[ -z $id ]] || docker stop "$id" >/dev/null
    wait # 남은 로그와 결과를 모두 출력한다.
    clean_or_die
  fi
  exit "$code"
}

run() {
  local memory id code
  memory=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' "$meminfo")
  ((memory >= min_memory_mb)) || die "여유 메모리가 ${memory}MB뿐이라 실행하지 않음 (${min_memory_mb}MB 필요)"
  [[ -n $(container frontend) ]] || die "$project의 frontend가 실행 중이 아님"
  find_stores
  [[ -z $(load_container) ]] || die "가상 트래픽이 이미 실행 중. 멈추려면: $0 $target stop"
  [[ -z $(load_container -a) ]] || clean_or_die # 앞선 실행이 남긴 것

  # 배포는 이 이미지를 받지 않으므로 여기서 받는다.
  if [[ $target == prod ]]; then
    compose pull -q --policy missing loadgenerator || die "loadgenerator 이미지를 받지 못함"
  else
    docker image inspect "$LOADGENERATOR_IMAGE" >/dev/null 2>&1 || die "이미지가 없음. 먼저 deploy/dev.sh up을 실행"
  fi

  run_id=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  export LOAD_RUN_ID=$run_id
  trap finish EXIT
  trap '' PIPE # 터미널이 끊겨도 정리는 끝까지 한다.
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  compose run -d -T --no-deps --pull never --name "$name" --label "polyglot-shop.load-run=$run_id" loadgenerator >/dev/null ||
    die "가상 트래픽을 시작하지 못함"
  started=1
  id=$(load_container -a) && [[ -n $id ]] || die "가상 트래픽 컨테이너를 찾지 못함"
  # 신호를 받으면 바로 정리하도록 뒤에서 실행하고 기다린다.
  # Ctrl+C는 자식에게도 가므로, 멈춘 뒤의 결과까지 출력하도록 로그는 터미널에서 떼어 놓는다.
  setsid docker logs -f "$id" &
  read -r code < <(docker wait "$id") || die "가상 트래픽의 종료 코드를 알 수 없음"
  exit "$code"
}

stop() {
  local id deadline=$((SECONDS + 40))
  find_stores
  id=$(load_container)
  [[ -n $id ]] || { echo "실행 중인 가상 트래픽이 없음"; clean_or_die; return; }
  docker stop "$id" >/dev/null || die "가상 트래픽을 멈추지 못함"
  # run이 살아 있으면 정리하고 컨테이너를 지운다. 강제로 끝났다면 여기서 정리한다.
  while [[ -n $(load_container -a) ]] && ((SECONDS < deadline)); do
    [[ -n $(pgrep -f "load.sh $target run") ]] || break
    sleep 0.5
  done
  [[ -n $(load_container -a) ]] || { echo "멈춤. 정리는 실행한 쪽에서 끝냄"; return; }
  clean_or_die
}

target=$1 run_id=''
case $2 in
  run) run ;;
  stop) stop ;;
  clean)
    find_stores
    [[ -z $(load_container) ]] || die "가상 트래픽이 실행 중. 먼저 멈추세요: $0 $target stop"
    clean_or_die
    ;;
  *) usage ;;
esac
