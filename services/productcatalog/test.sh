#!/usr/bin/env bash
# 상품 서비스의 모든 테스트. 호스트에는 Docker만 있으면 된다.
# 1) 실제 PostgreSQL로 Go 통합 테스트  2) 런타임 이미지의 시작, 회복, 종료 확인
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"

POSTGRES_IMAGE=postgres:18.7-alpine3.25@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5
prefix=productcatalog-test
run=$prefix-$$
net=$run-net db=$run-db go=$run-go app=$run-app

cleanup() {
  docker rm -fv "$go" "$app" "$db" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
  echo "실패: $*" >&2
  docker logs --tail 50 "$app" >&2 2>/dev/null || true
  exit 1
}

# 비밀번호는 실행할 때마다 만들고 명령 인자에 드러나지 않게 환경 변수로 넘긴다.
POSTGRES_PASSWORD=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
DATABASE_URL="postgres://postgres:$POSTGRES_PASSWORD@$db:5432/postgres?sslmode=disable"
TEST_DATABASE_URL=$DATABASE_URL
export POSTGRES_PASSWORD DATABASE_URL TEST_DATABASE_URL

start_db() {
  docker run -d --name "$db" --network "$net" -m 384m -e POSTGRES_PASSWORD "$POSTGRES_IMAGE" >/dev/null
}

healthy() { docker exec "$app" /productcatalog healthcheck >/dev/null 2>&1; }

# wait_for <초> <설명> <명령...>
wait_for() {
  local deadline=$((SECONDS + $1)) what=$2
  shift 2
  until "$@"; do
    ((SECONDS < deadline)) || fail "$what"
    sleep 0.5
  done
}
db_ready() { docker exec "$db" pg_isready -q -h 127.0.0.1 -U postgres; }
unhealthy() { ! healthy; }

echo "== 이미지 빌드"
docker build --target test -t "$prefix:test" -f services/productcatalog/Dockerfile .
docker build --target runtime --build-arg GIT_SHA=test-sha -t "$prefix:runtime" -f services/productcatalog/Dockerfile .

echo "== Go 테스트"
docker network create "$net" >/dev/null
start_db
wait_for 60 "PostgreSQL이 준비되지 않음" db_ready
docker run --name "$go" --network "$net" -e TEST_DATABASE_URL "$prefix:test"

echo "== 런타임 이미지: 빈 DB가 늦게 떠도 시작"
docker rm -fv "$db" >/dev/null
docker run -d --name "$app" --network "$net" -m 64m --read-only -e DATABASE_URL "$prefix:runtime" >/dev/null
sleep 2
if healthy; then fail "DB가 없는데 healthcheck가 성공함"; fi
start_db
wait_for 30 "늦게 뜬 DB에 연결하지 못함" healthy
started=$(docker inspect -f '{{.State.StartedAt}}' "$app")

echo "== 런타임 이미지: DB 중단과 회복"
docker stop "$db" >/dev/null
wait_for 15 "DB가 멈췄는데 healthcheck가 계속 성공함" unhealthy
docker start "$db" >/dev/null
wait_for 30 "DB가 돌아왔는데 회복하지 못함" healthy
[[ $(docker inspect -f '{{.State.StartedAt}} {{.State.Running}}' "$app") == "$started true" ]] ||
  fail "서비스가 재시작됨"

echo "== 런타임 이미지: 사용자, 버전, 종료"
[[ $(docker inspect -f '{{.Config.User}}' "$app") == 65532:65532 ]] || fail "root로 실행됨"
grep -q '"version":"test-sha"' <<<"$(docker logs "$app")" || fail "GIT_SHA가 기록되지 않음"
begin=$SECONDS
docker stop -t 10 "$app" >/dev/null
[[ $(docker inspect -f '{{.State.ExitCode}}' "$app") == 0 ]] || fail "SIGTERM에 정상 종료하지 않음"
((SECONDS - begin < 10)) || fail "종료가 10초를 넘김"

echo "productcatalog 테스트 통과"
