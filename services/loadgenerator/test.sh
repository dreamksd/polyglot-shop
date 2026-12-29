#!/usr/bin/env bash
# 가상 트래픽의 모든 테스트. 호스트에는 Docker만 있으면 된다.
# 1) 가짜 쇼핑몰로 통합 테스트  2) 런타임 이미지의 메모리, 종료 코드, SIGTERM, 로그 확인
# 서로 영향이 없으므로 모두 동시에 실행한다.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"

run=loadgenerator-test-$$
net=$run-net
tmp=$(mktemp -d)
containers=("$run-unit" "$run"-{full,term,hang,early,down,config} "$run"-shop-{full,term,hang})

cleanup() {
  status=$?
  trap - EXIT
  jobs -p | xargs -r kill 2>/dev/null || true
  docker rm -fv "${containers[@]}" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  docker rmi "$run:test" "$run:runtime" >/dev/null 2>&1 || true
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() { echo "실패: $*" >&2; exit 1; }
state() { docker inspect -f "{{.State.$2}}" "$run-$1"; }

# start_shop <이름> [매달릴 때]
start_shop() {
  local name=$1
  shift
  docker run -d --name "$run-shop-$name" --network "$net" --network-alias "shop-$name" -m 256m "$run:test" python3 -m tests.fake_shop "$@" >/dev/null
  for _ in {1..50}; do
    if docker exec "$run-shop-$name" python3 -c 'import urllib.request as u; u.urlopen("http://127.0.0.1:8080/state")' 2>/dev/null; then return; fi
    sleep 0.2
  done
  fail "$name: 가짜 쇼핑몰이 뜨지 않음"
}
# start <이름> [환경 변수...]. 상한 128MB에 스왑까지 막는다.
start() {
  local name=$1 args=()
  shift
  for value in "$@"; do args+=(-e "$value"); done
  docker run -d --name "$run-$name" --network "$net" --memory 128m --memory-swap 128m --read-only --cap-drop ALL \
    -e TARGET_URL="http://shop-$name:8080" "${args[@]}" "$run:runtime" >/dev/null
}
# finished <이름> <종료 코드>: 끝나기를 기다린 뒤 종료 코드와 로그를 확인한다.
finished() {
  local name=$1 code
  code=$(timeout 60 docker wait "$run-$name") || fail "$name: 끝나지 않음"
  docker logs "$run-$name" >"$tmp/$name" 2>&1
  [[ $code == "$2" && $(state "$name" OOMKilled) == false ]] || fail "$name: 종료 코드 $code (기대: $2): $(tail -5 "$tmp/$name")"
  if grep -qv '^{.*}$' "$tmp/$name"; then fail "$name: JSON이 아닌 로그: $(grep -v '^{.*}$' "$tmp/$name" | head -3)"; fi
  if grep -qiE '@test\.invalid|password|session=|cart=' "$tmp/$name"; then fail "$name: 이메일, 비밀번호나 쿠키가 로그에 남음"; fi
}
shop_state() {
  docker exec "$run-shop-$1" python3 -c 'import urllib.request as u; print(u.urlopen("http://127.0.0.1:8080/state").read().decode())'
}
# wait_shop <이름> <파이썬 식>: 가짜 쇼핑몰의 상태 s가 조건을 만족할 때까지 기다린다.
wait_shop() {
  for _ in {1..80}; do
    if shop_state "$1" | python3 -c 'import json, sys; s = json.load(sys.stdin); sys.exit(not eval(sys.argv[1]))' "$2"; then return; fi
    sleep 0.3
  done
  fail "$1: 기다려도 $2이(가) 아님"
}
# terminate <이름> <종료 코드>: SIGTERM을 보내고 10초 안에 끝나는지 확인한다.
terminate() {
  local began=$EPOCHREALTIME
  docker kill -s TERM "$run-$1" >/dev/null
  finished "$1" "$2"
  local took=$(((${EPOCHREALTIME/[.,]/} - ${began/[.,]/}) / 1000))
  ((took < 10000)) || fail "$1: SIGTERM 뒤 종료에 ${took}ms가 걸림"
  echo "통과: $1: SIGTERM 뒤 ${took}ms에 종료"
}
# check <이름> <파이썬 식>. 결과 줄 r과 가짜 쇼핑몰의 상태 s로 확인한다.
check() {
  shop_state "$1" >"$tmp/$1.state"
  python3 - "$tmp/$1" "$tmp/$1.state" "$2" <<'PY' || fail "$1: $2"
import json, sys
lines = [json.loads(line) for line in open(sys.argv[1])]
r = next(line for line in lines if line["msg"] == "가상 트래픽 결과")
s = json.load(open(sys.argv[2]))
if not eval(sys.argv[3]):
    print({k: v for k, v in r.items() if k != "routes"}, s, sep="\n", file=sys.stderr)
    sys.exit(1)
PY
}

check_full() {
  start_shop full
  start full LOAD_USERS=100 LOAD_MEMBERS=10 LOAD_DURATION_SECONDS=20 LOAD_RUN_ID=full1
  local cgroup peak=''
  cgroup=/sys/fs/cgroup/system.slice/docker-$(docker inspect -f '{{.Id}}' "$run-full").scope/memory.peak
  while [[ $(state full Running) == true ]]; do
    peak=$(cat "$cgroup" 2>/dev/null || echo "$peak")
    sleep 0.5
  done
  finished full 0
  if grep -q py.warnings "$tmp/full"; then fail "full: 라이브러리의 경고가 로그에 섞임"; fi
  [[ $(docker inspect -f '{{.Config.User}}' "$run-full") == 65532:65532 ]] || fail "root로 실행됨"
  grep -q '"version": "test-sha".*"run_id": "full1"' "$tmp/full" || fail "시작 로그에 GIT_SHA나 실행 ID가 없음"
  check full 's["accounts"] == r["sign_ups"] == 10 and s["orders"] == r["orders"] > 0'
  check full 's["carts"] == 0 and not s["violations"] and s["requests"] == r["requests"] and r["failures"] == 0'
  echo "통과: 사용자 100명, 최대 메모리 $((${peak:-0} / 1024 / 1024))MB / 128MB"
}
check_term() {
  start_shop term
  start term LOAD_USERS=30 LOAD_MEMBERS=3 LOAD_DURATION_SECONDS=100
  wait_shop term 's["filled"] > 10'
  terminate term 0
  check term 's["filled"] > 10 and s["carts"] == 0 and not s["violations"] and r["failures"] == 0'
}
# 쇼핑몰이 매달려 장바구니를 비울 수 없어도 제한 안에 끝나고 결과를 남긴다.
check_hang() {
  start_shop hang hang-after-add
  start hang LOAD_USERS=5 LOAD_MEMBERS=2
  wait_shop hang 's["hanging"]'
  terminate hang 1
  grep -q '비우지 못한 사용자가 있음' "$tmp/hang" || fail "hang: 비우지 못한 것을 알리지 않음"
  grep -q '가상 트래픽 결과' "$tmp/hang" || fail "hang: 결과가 없음"
}
check_exits() {
  start config LOAD_USERS=101
  start early
  # PID 1은 처리기를 두기 전에 받은 SIGTERM을 무시하므로, 둔 직후(모듈을 불러오는 중)에 보낸다.
  local pid caught=0
  pid=$(state early Pid)
  for _ in {1..500}; do
    caught=$(sed -n 's/^SigCgt:\t*//p' "/proc/$pid/status" 2>/dev/null) || caught=0
    ((0x${caught:-0} & 0x4000)) && break
    sleep 0.02
  done
  terminate early 1
  grep -q '시작하기 전에 중단됨' "$tmp/early" || fail "early: 중단된 것을 알리지 않음"
  start down LOAD_DURATION_SECONDS=10 # shop-down은 없는 주소다.
  finished config 2
  grep -q 'LOAD_USERS' "$tmp/config" || fail "설정 오류를 알리지 않음"
  finished down 1
  grep -q '"failure_rate": 1.0' "$tmp/down" || fail "접속하지 못했는데 실패율이 100%가 아님"
  echo "통과: 잘못된 설정은 2, 접속 실패는 1로 끝남"
}
check_unit() {
  local status=0
  docker run --name "$run-unit" -m 512m "$run:test" >"$tmp/unit" 2>&1 || status=$?
  ((status == 0)) || { cat "$tmp/unit"; fail "통합 테스트"; }
  echo "통과: 통합 테스트 $(sed -n 's/^Ran \([0-9]* tests in .*\)/\1/p' "$tmp/unit")"
}

echo "== 이미지 빌드"
docker build -q --target test -t "$run:test" -f services/loadgenerator/Dockerfile . >/dev/null
docker build -q --target runtime --build-arg GIT_SHA=test-sha -t "$run:runtime" -f services/loadgenerator/Dockerfile . >/dev/null
docker network create "$net" >/dev/null

echo "== 통합 테스트와 런타임 확인"
pids=() failed=''
for name in unit full term hang exits; do
  "check_$name" &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
[[ -z $failed ]] || { echo "loadgenerator 테스트 실패" >&2; exit 1; }
echo "loadgenerator 테스트 통과"
