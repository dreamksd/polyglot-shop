#!/usr/bin/env bash
# 장바구니 서비스의 모든 테스트. 호스트에는 Docker만 있으면 된다.
# 1) 실제 Redis로 통합 테스트  2) 런타임 이미지의 시작, 부하, 회복, 종료 확인
# 두 묶음은 서로 다른 Redis를 쓰므로 동시에 실행한다.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"

REDIS_IMAGE=redis:8.12.2-alpine3.23@sha256:7c001f908c1ff6b7cb87fabf75dce17abea4de0f4a4a1e26d94a43a7c2a4ddb2
run=cart-test-$$
net=$run-net test_redis=$run-testredis unit=$run-unit redis=$run-redis app=$run-app load=$run-load waiting=$run-waiting
tmp=$(mktemp -d)

cleanup() {
  status=$?
  trap - EXIT
  jobs -p | xargs -r kill 2>/dev/null || true
  docker rm -fv "$unit" "$test_redis" "$app" "$redis" "$load" "$waiting" "$run-noconfig" >/dev/null 2>&1 || true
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

# wait_for <초> <설명> <명령...>
wait_for() {
  local deadline=$((SECONDS + $1)) what=$2
  shift 2
  until "$@"; do
    ((SECONDS < deadline)) || fail "$what"
    sleep 0.3
  done
}
start_redis() { docker run -d --name "$1" --network "$net" -m 96m "$REDIS_IMAGE" >/dev/null; }
redis_ready() { [[ $(docker exec "$1" redis-cli ping 2>/dev/null) == PONG ]]; }
healthy() { docker exec "$app" /app/cart healthcheck >/dev/null 2>&1; }
unhealthy() { ! healthy; }
state() { docker inspect -f "{{.State.$2}}" "$1"; }

integration_tests() {
  start_redis "$test_redis"
  wait_for 30 "Redis가 준비되지 않음" redis_ready "$test_redis"
  docker run --name "$unit" --network "$net" -m 512m -e REDIS_ADDR="$test_redis:6379" "$run:test" -noColor
}

# 상한 160MB에 스왑까지 막는다. 추적을 켠 채 수집기는 없는, 메모리를 가장 많이 쓰는 상황이다.
start_app() {
  docker run -d --name "$1" --network "$net" --memory 160m --memory-swap 160m --read-only --cap-drop ALL \
    -e REDIS_ADDR="$redis:6379" -e OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:1 "$run:runtime" >/dev/null
}

runtime_checks() {
  # 중간에 실패해도 함께 돌던 헬스체크 반복이 남지 않게 한다.
  trap 'jobs -p | xargs -r kill 2>/dev/null || true' EXIT
  echo "== 런타임: Redis가 늦게 떠도 시작"
  start_app "$app"
  start_app "$waiting"
  sleep 2
  if healthy; then fail "Redis가 없는데 healthcheck가 성공함"; fi
  docker stop -t 10 "$waiting" >/dev/null
  [[ $(state "$waiting" ExitCode) == 0 ]] || fail "Redis를 기다리는 중에 SIGTERM으로 정상 종료하지 않음"
  if docker run --name "$run-noconfig" "$run:runtime" >/dev/null 2>&1; then fail "REDIS_ADDR 없이 실행됨"; fi
  start_redis "$redis"
  wait_for 15 "늦게 뜬 Redis에 연결하지 못함" healthy
  local started
  started=$(state "$app" StartedAt)

  echo "== 런타임: 50명 동시 요청, 상한 160MB"
  # 같은 메모리를 쓰는 헬스체크도 운영에서처럼 함께 실행한다.
  while sleep 0.5; do healthy || true; done &
  local checker=$! token
  token=$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')
  LOAD_TOKEN=$token docker run --name "$load" --network "$net" -m 512m -e REDIS_ADDR="$redis:6379" -e LOAD_TARGET="$app:50051" -e LOAD_TOKEN \
    "$run:test" -noColor -class PolyglotShop.Carts.Tests.LoadTests || fail "부하 시험 실패"
  kill "$checker"
  wait "$checker" 2>/dev/null || true
  [[ $(state "$app" OOMKilled) == false && $(state "$app" Running) == true ]] || fail "부하 중에 죽음(메모리 상한 초과 등)"
  wait_for 5 "부하 뒤에 healthcheck가 실패함" healthy
  report_memory
  docker exec "$redis" redis-cli --scan >"$tmp/keys"
  grep -q '^cart:guest:[0-9a-f]\{64\}$' "$tmp/keys" || fail "비회원 장바구니의 키가 없음"
  if grep -qF -e "$token" "$tmp/keys"; then fail "Redis 키에 토큰 원문이 있음"; fi

  echo "== 런타임: Redis 중단과 회복"
  docker stop "$redis" >/dev/null
  wait_for 10 "Redis가 멈췄는데 healthcheck가 계속 성공함" unhealthy
  docker start "$redis" >/dev/null
  wait_for 15 "Redis가 돌아왔는데 회복하지 못함" healthy
  [[ $(state "$app" StartedAt) == "$started" && $(state "$app" Running) == true ]] || fail "서비스가 재시작됨"

  echo "== 런타임: 사용자, 종료, 로그"
  [[ $(docker inspect -f '{{.Config.User}}' "$app") == 1654:1654 ]] || fail "root로 실행됨"
  local begin=$SECONDS
  docker stop -t 10 "$app" >/dev/null
  [[ $(state "$app" ExitCode) == 0 && $(state "$app" OOMKilled) == false ]] || fail "SIGTERM에 정상 종료하지 않음"
  ((SECONDS - begin < 10)) || fail "종료가 10초를 넘김"
  docker logs "$app" >"$tmp/logs" 2>&1
  grep -q '"version":"test-sha"' "$tmp/logs" || fail "GIT_SHA가 기록되지 않음"
  grep -q 'CartService/AddItem' "$tmp/logs" || fail "요청 로그가 없음"
  if grep -qv '^{.*}$' "$tmp/logs"; then fail "JSON이 아닌 로그: $(grep -v '^{.*}$' "$tmp/logs" | head -3)"; fi
  if grep -qF -e "$token" "$tmp/logs"; then fail "로그에 토큰 원문이 있음"; fi
}

report_memory() {
  local peak
  peak=$(cat "/sys/fs/cgroup/system.slice/docker-$(docker inspect -f '{{.Id}}' "$app").scope/memory.peak" 2>/dev/null) || peak=
  [[ -z $peak ]] || echo "최대 메모리: $((peak / 1024 / 1024))MB / 160MB"
}

echo "== 이미지 빌드"
docker build -q --target test -t "$run:test" -f services/cart/Dockerfile . >/dev/null
docker build -q --target runtime --build-arg GIT_SHA=test-sha -t "$run:runtime" -f services/cart/Dockerfile . >/dev/null
docker network create "$net" >/dev/null

(integration_tests) >"$tmp/integration" 2>&1 &
integration=$!
runtime_status=0
(runtime_checks) || runtime_status=$?
integration_status=0
wait "$integration" || integration_status=$?
echo "== 통합 테스트"
cat "$tmp/integration"
((runtime_status == 0 && integration_status == 0)) || { echo "cart 테스트 실패" >&2; exit 1; }
echo "cart 테스트 통과"
