#!/usr/bin/env bash
# 주문 서비스의 모든 테스트. 호스트에는 Docker만 있으면 된다.
# 1) 실제 PostgreSQL로 통합 테스트  2) 런타임 이미지의 시작, 부하, 회복, 종료 확인
# 두 묶음은 서로 다른 DB를 쓰므로 동시에 실행한다.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"

POSTGRES_IMAGE=postgres:18.7-alpine3.25@sha256:8b91ad9fee480dd9c050dd82285299bd6922db2a7cf19afb00fdb936ec561ce5
run=order-test-$$
net=$run-net test_db=$run-testdb unit=$run-unit db=$run-db app=$run-app peers=$run-peers waiting=$run-waiting
tmp=$(mktemp -d)

cleanup() {
  status=$?
  trap - EXIT
  jobs -p | xargs -r kill 2>/dev/null || true
  docker rm -fv "$unit" "$test_db" "$app" "$db" "$peers" "$waiting" "$run-noconfig" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  docker rmi "$run:test" "$run:runtime" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
  echo "실패: $*" >&2
  docker logs --tail 50 "$app" >&2 2>/dev/null || true
  exit 1
}

# 비밀번호는 실행할 때마다 만들고 명령 인자에 드러나지 않게 환경 변수로 넘긴다.
PGPASSWORD=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
POSTGRES_PASSWORD=$PGPASSWORD
TEST_DATABASE_URL="postgres://postgres:$PGPASSWORD@$test_db:5432/postgres?sslmode=disable"
# 배포할 때처럼 주소에는 비밀번호를 넣지 않고 PGPASSWORD로 넘긴다.
DATABASE_URL="postgres://postgres@$db:5432/postgres?sslmode=disable"
export POSTGRES_PASSWORD PGPASSWORD DATABASE_URL TEST_DATABASE_URL

# wait_for <초> <설명> <명령...>
wait_for() {
  local deadline=$((SECONDS + $1)) what=$2
  shift 2
  until "$@"; do
    ((SECONDS < deadline)) || fail "$what"
    sleep 0.3
  done
}
start_db() { docker run -d --name "$1" --network "$net" -m 384m -e POSTGRES_PASSWORD "$POSTGRES_IMAGE" -c fsync=off >/dev/null; }
db_ready() { docker exec "$1" pg_isready -q -h 127.0.0.1 -U postgres; }
healthy() { docker exec "$app" /usr/bin/java @/app/healthcheck.args >/dev/null 2>&1; }
unhealthy() { ! healthy; }
peers_ready() { [[ $(docker logs "$peers" 2>&1) == *준비됨* ]]; }
state() { docker inspect -f "{{.State.$2}}" "$1"; }

integration_tests() {
  start_db "$test_db"
  wait_for 60 "PostgreSQL이 준비되지 않음" db_ready "$test_db"
  docker run --name "$unit" --network "$net" -m 768m -e TEST_DATABASE_URL "$run:test"
}

# 상한 512MB에 스왑까지 막는다. 추적을 켠 채 수집기는 없는, 메모리를 가장 많이 쓰는 상황이다.
start_app() {
  docker run -d --name "$1" --network "$net" --memory 512m --memory-swap 512m --read-only --cap-drop ALL \
    -e DATABASE_URL -e PGPASSWORD -e CART_ADDR="$peers:50051" -e CATALOG_ADDR="$peers:50052" \
    -e OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:1 "$run:runtime" >/dev/null
}

runtime_checks() {
  echo "== 런타임: 빈 DB가 늦게 떠도 시작"
  start_app "$app"
  start_app "$waiting"
  docker run -d --name "$peers" --network "$net" -m 512m "$run:test" shop.order.Peers >/dev/null
  sleep 2
  if healthy; then fail "DB가 없는데 healthcheck가 성공함"; fi
  docker stop -t 10 "$waiting" >/dev/null
  [[ $(state "$waiting" ExitCode) == 0 ]] || fail "DB를 기다리는 중에 SIGTERM으로 정상 종료하지 않음"
  if docker run --name "$run-noconfig" -e DATABASE_URL "$run:runtime" >/dev/null 2>&1; then fail "CART_ADDR 없이 실행됨"; fi
  start_db "$db"
  wait_for 28 "늦게 뜬 DB에 연결하지 못함" healthy
  local started
  started=$(state "$app" StartedAt)

  echo "== 런타임: 동시 요청 50개씩, 상한 512MB"
  wait_for 20 "가짜 cart와 catalog가 준비되지 않음" peers_ready
  # 같은 메모리를 쓰는 헬스체크도 운영에서처럼 함께 실행한다.
  while sleep 0.5; do healthy || true; done &
  local checker=$!
  docker exec "$peers" java -Xmx128m -XX:+UseSerialGC --sun-misc-unsafe-memory-access=allow --enable-native-access=ALL-UNNAMED \
    -cp 'target/test-classes:target/classes:target/test-lib/*' shop.order.Peers "$app:50051" || fail "부하 시험 실패"
  kill "$checker"
  wait "$checker" 2>/dev/null || true
  [[ $(state "$app" OOMKilled) == false && $(state "$app" Running) == true ]] || fail "부하 중에 죽음(메모리 상한 초과 등)"
  wait_for 5 "부하 뒤에 healthcheck가 실패함" healthy
  report_memory

  echo "== 런타임: DB 중단과 회복"
  docker stop "$db" >/dev/null
  wait_for 15 "DB가 멈췄는데 healthcheck가 계속 성공함" unhealthy
  docker start "$db" >/dev/null
  wait_for 30 "DB가 돌아왔는데 회복하지 못함" healthy
  [[ $(state "$app" StartedAt) == "$started" && $(state "$app" Running) == true ]] || fail "서비스가 재시작됨"

  echo "== 런타임: 사용자, 종료, 로그"
  [[ $(docker inspect -f '{{.Config.User}}' "$app") == 65532:65532 ]] || fail "root로 실행됨"
  local begin=$SECONDS
  docker stop -t 10 "$app" >/dev/null
  [[ $(state "$app" ExitCode) == 0 && $(state "$app" OOMKilled) == false ]] || fail "SIGTERM에 정상 종료하지 않음"
  ((SECONDS - begin < 10)) || fail "종료가 10초를 넘김"
  docker logs "$app" >"$tmp/logs" 2>&1
  grep -q '"version":"test-sha"' "$tmp/logs" || fail "GIT_SHA가 기록되지 않음"
  grep -q '"msg":"종료 완료"' "$tmp/logs" || fail "종료 절차가 끝나지 않음"
  if grep -qv '^{.*}$' "$tmp/logs"; then fail "JSON이 아닌 로그: $(grep -v '^{.*}$' "$tmp/logs" | head -3)"; fi
  if grep -qF "$PGPASSWORD" "$tmp/logs"; then fail "로그에 비밀번호가 있음"; fi
}

report_memory() {
  local peak
  peak=$(cat "/sys/fs/cgroup/system.slice/docker-$(docker inspect -f '{{.Id}}' "$app").scope/memory.peak" 2>/dev/null) || peak=
  [[ -z $peak ]] || echo "최대 메모리: $((peak / 1024 / 1024))MB / 512MB"
}

echo "== 이미지 빌드"
docker build -q --target test -t "$run:test" -f services/order/Dockerfile . >/dev/null
docker build -q --target runtime --build-arg GIT_SHA=test-sha -t "$run:runtime" -f services/order/Dockerfile . >/dev/null
docker network create "$net" >/dev/null

(integration_tests) >"$tmp/integration" 2>&1 &
integration=$!
runtime_status=0
(runtime_checks) || runtime_status=$?
integration_status=0
wait "$integration" || integration_status=$?
echo "== 통합 테스트"
cat "$tmp/integration"
((runtime_status == 0 && integration_status == 0)) || { echo "order 테스트 실패" >&2; exit 1; }
echo "order 테스트 통과"
