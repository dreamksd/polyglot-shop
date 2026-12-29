#!/usr/bin/env bash
# 추천 서비스의 모든 테스트. 호스트에는 Docker만 있으면 된다.
# 1) 가짜 상품 서비스로 통합 테스트  2) 런타임 이미지의 시작, 부하, 회복, 종료 확인
# 두 묶음은 서로 영향이 없으므로 동시에 실행한다.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"

run=recommendation-test-$$
net=$run-net unit=$run-unit app=$run-app catalog=$run-catalog client=$run-client early=$run-early
tmp=$(mktemp -d)

cleanup() {
  status=$?
  trap - EXIT
  jobs -p | xargs -r kill 2>/dev/null || true
  docker rm -fv "$unit" "$app" "$catalog" "$client" "$early" "$run-noconfig" >/dev/null 2>&1 || true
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
healthy() { docker exec "$app" python3 -m recommendation healthcheck >/dev/null 2>&1; }
state() { docker inspect -f "{{.State.$2}}" "$1"; }
# load <동시 요청> <반복> [overload]
load() { docker exec "$client" python3 -m tests.load "$app:50051" "$@"; }
recommends() { load 1 1 >/dev/null 2>&1; }
# 추천이 1초 안에 UNAVAILABLE로 끝나고 자신은 정상인지 확인한다.
isolated() {
  load 5 2 >"$tmp/outage" 2>&1 || true
  grep -q "{'UNAVAILABLE': 10}" "$tmp/outage" || fail "$1: UNAVAILABLE이 아님: $(tail -3 "$tmp/outage")"
  if grep -q '1초를 넘김' "$tmp/outage"; then fail "$1: 1초를 넘김"; fi
  healthy || fail "$1: 자신의 healthcheck까지 실패함"
}

# 상한 128MB에 스왑까지 막는다. 추적을 켠 채 수집기는 없는, 메모리를 가장 많이 쓰는 상황이다.
start_app() {
  docker run -d --name "$1" --network "$net" --memory 128m --memory-swap 128m --read-only --cap-drop ALL \
    -e CATALOG_ADDR="$catalog:50051" -e OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:1 "$run:runtime" >/dev/null
}

runtime_checks() {
  # 중간에 실패해도 함께 돌던 헬스체크 반복이 남지 않게 한다.
  trap 'jobs -p | xargs -r kill 2>/dev/null || true' EXIT
  echo "== 런타임: 상품 서비스보다 먼저 떠도 시작"
  docker run -d --init --name "$client" --network "$net" -m 256m "$run:test" sleep infinity >/dev/null
  start_app "$app"
  start_app "$early"
  docker stop -t 10 "$early" >/dev/null
  [[ $(state "$early" ExitCode) == 0 ]] || fail "시작하는 중에 SIGTERM으로 정상 종료하지 않음"
  if docker run --name "$run-noconfig" "$run:runtime" >"$tmp/noconfig" 2>&1; then fail "CATALOG_ADDR 없이 실행됨"; fi
  grep -q '^{.*CATALOG_ADDR.*}$' "$tmp/noconfig" || fail "설정 오류를 JSON 로그로 남기지 않음"
  wait_for 10 "healthcheck가 성공하지 않음" healthy
  isolated "상품 서비스가 없을 때"
  docker run -d --name "$catalog" --network "$net" -m 256m "$run:test" python3 -m tests.catalog_server >/dev/null
  wait_for 10 "늦게 뜬 상품 서비스에 연결하지 못함" recommends
  local started
  started=$(state "$app" StartedAt)

  echo "== 런타임: 상품 500개, 동시 요청, 상한 128MB"
  # 같은 메모리를 쓰는 헬스체크도 운영에서처럼 함께 실행한다.
  while sleep 0.5; do healthy || true; done &
  local checker=$!
  load 5 60 || fail "부하 시험 실패"
  # 처리량을 넘는 요청이 한꺼번에 와도 죽지 않고, 지나가면 다시 답한다.
  load 200 5 overload || fail "과부하 시험 실패"
  kill "$checker"
  wait "$checker" 2>/dev/null || true
  [[ $(state "$app" OOMKilled) == false && $(state "$app" Running) == true ]] || fail "부하 중에 죽음(메모리 상한 초과 등)"
  wait_for 5 "부하 뒤에 healthcheck가 실패함" healthy
  wait_for 5 "부하 뒤에 추천하지 못함" recommends
  report_memory

  echo "== 런타임: 상품 서비스의 중단·매달림과 회복"
  docker stop "$catalog" >/dev/null
  isolated "상품 서비스가 꺼졌을 때"
  sleep 3
  docker start "$catalog" >/dev/null
  wait_for 8 "상품 서비스가 돌아왔는데 회복하지 못함" recommends
  docker pause "$catalog" >/dev/null
  isolated "상품 서비스가 매달렸을 때"
  docker unpause "$catalog" >/dev/null
  wait_for 5 "상품 서비스가 다시 답하는데 회복하지 못함" recommends
  [[ $(state "$app" StartedAt) == "$started" && $(state "$app" Running) == true ]] || fail "서비스가 재시작됨"

  echo "== 런타임: 사용자, 종료, 로그"
  [[ $(docker inspect -f '{{.Config.User}}' "$app") == 65532:65532 ]] || fail "root로 실행됨"
  local begin=$SECONDS
  docker stop -t 10 "$app" >/dev/null
  [[ $(state "$app" ExitCode) == 0 && $(state "$app" OOMKilled) == false ]] || fail "SIGTERM에 정상 종료하지 않음"
  ((SECONDS - begin < 10)) || fail "종료가 10초를 넘김"
  docker logs "$app" >"$tmp/logs" 2>&1
  grep -q '"version": "test-sha"' "$tmp/logs" || fail "GIT_SHA가 기록되지 않음"
  grep -q 'RecommendationService/ListRecommendations' "$tmp/logs" || fail "요청 로그가 없음"
  grep -q '종료 완료' "$tmp/logs" || fail "종료를 마치지 못함"
  if grep -qv '^{.*}$' "$tmp/logs"; then fail "JSON이 아닌 로그: $(grep -v '^{.*}$' "$tmp/logs" | head -3)"; fi
}

report_memory() {
  local peak
  peak=$(cat "/sys/fs/cgroup/system.slice/docker-$(docker inspect -f '{{.Id}}' "$app").scope/memory.peak" 2>/dev/null) || peak=
  [[ -z $peak ]] || echo "최대 메모리: $((peak / 1024 / 1024))MB / 128MB"
}

echo "== 이미지 빌드"
docker build -q --target test -t "$run:test" -f services/recommendation/Dockerfile . >/dev/null
docker build -q --target runtime --build-arg GIT_SHA=test-sha -t "$run:runtime" -f services/recommendation/Dockerfile . >/dev/null
docker network create "$net" >/dev/null

docker run --name "$unit" -m 512m "$run:test" >"$tmp/integration" 2>&1 &
integration=$!
runtime_status=0
(runtime_checks) || runtime_status=$?
integration_status=0
wait "$integration" || integration_status=$?
echo "== 통합 테스트"
cat "$tmp/integration"
((runtime_status == 0 && integration_status == 0)) || { echo "recommendation 테스트 실패" >&2; exit 1; }
echo "recommendation 테스트 통과"
