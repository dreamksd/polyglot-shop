#!/usr/bin/env bash
# load.sh 검사. 임시 HOME과 따로 띄운 PostgreSQL, Redis, 가짜 가상 트래픽 컨테이너를 쓴다.
# load.sh가 부르는 docker는 이 테스트가 만든 컨테이너만 다룰 수 있어 운영과 개발 환경에 닿지 않는다.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/.." && pwd)
image_of() { sed -n "s/^ *image: \\($1:.*\\)/\\1/p" "$here/compose.yaml"; }
REAL_DOCKER=$(command -v docker)
work=$(mktemp -d)
export REAL_DOCKER LOAD_PROJECT=polyglot-load-test-$$ CTL=$work/ctl HOME=$work/home PATH=$work/bin:$PATH
export LOAD_MEMINFO=$CTL/meminfo FAKE_IMAGE
FAKE_IMAGE=$(image_of redis)
root=$HOME/polyglot-shop-deploy
mkdir -p "$CTL" "$work/bin" "$root/live/deploy"

# shellcheck disable=SC2329 # trap이 부른다.
cleanup() {
  local ids
  trap '' HUP INT TERM
  jobs -p | xargs -r kill 2>/dev/null || true
  ids=$("$REAL_DOCKER" ps -aq --filter "label=com.docker.compose.project=$LOAD_PROJECT")
  # shellcheck disable=SC2086 # ID마다 나눈다.
  [[ -z $ids ]] || "$REAL_DOCKER" rm -fv $ids >/dev/null
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# --- 가짜 docker. compose는 흉내 내고, 나머지는 이 테스트의 컨테이너일 때만 진짜로 넘긴다.
cat >"$work/bin/docker" <<'D'
#!/usr/bin/env bash
refuse() { echo "docker $*" >>"$CTL/violation"; echo "허락하지 않은 docker 호출" >&2; exit 1; }
case $1 in
  ps) [[ " $* " == *" label=com.docker.compose.project=$LOAD_PROJECT "* ]] || refuse "$@" ;;
  exec | stop | logs | wait | rm)
    for arg in "${@:2}"; do [[ $arg == -* ]] || break; done
    [[ $("$REAL_DOCKER" inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$arg" 2>/dev/null) == "$LOAD_PROJECT" ]] || refuse "$@"
    ;;
  compose)
    echo "$*" >>"$CTL/compose"
    [[ " $* " == *" -p $LOAD_PROJECT "* ]] || refuse "$@"
    case " $* " in
      *" pull "*) [[ ! -e $CTL/no-image ]]; exit ;;
      *" run -d "*)
        # load.sh가 준 이름과 라벨로 만든다. $CTL/seconds초 뒤 $CTL/code로 끝난다.
        args=(--label "com.docker.compose.project=$LOAD_PROJECT" --label com.docker.compose.service=loadgenerator --label com.docker.compose.oneoff=True)
        while (($#)); do
          case $1 in --name | --label) args+=("$1" "$2"); shift ;; esac
          shift
        done
        exec "$REAL_DOCKER" run -d --init "${args[@]}" --network none --entrypoint sh "$FAKE_IMAGE" -c \
          "trap 'echo 결과: 중단; exit 0' TERM; echo 시작 $LOAD_RUN_ID; sleep $(<"$CTL/seconds") & wait; echo 결과: 끝; exit $(<"$CTL/code")"
        ;;
      *) refuse "$@" ;;
    esac
    ;;
  *) refuse "$@" ;;
esac
exec "$REAL_DOCKER" "$@"
D
chmod +x "$work/bin/docker"

fail() { echo "실패: $*" >&2; [[ ! -f $work/out ]] || sed 's/^/  | /' "$work/out" >&2; exit 1; }
equal() { [[ $2 == "$3" ]] || fail "$1: '$2' (기대값 '$3')"; }
has() { grep -qF -- "$2" "$1" || fail "$1에 '$2'가 없음"; }
# load <기대 종료 코드> <인자...>
load() {
  local want=$1 code=0
  shift
  "$here/load.sh" "$@" >"$work/out" 2>&1 </dev/null || code=$?
  cat "$work/out" >>"$work/all-output"
  equal "load.sh $* 종료 코드" "$code" "$want"
}
service() { # service <이름> <docker run 인자...>
  "$REAL_DOCKER" run -d --name "$LOAD_PROJECT-$1" --label "com.docker.compose.project=$LOAD_PROJECT" \
    --label "com.docker.compose.service=$1" --label com.docker.compose.oneoff=False "${@:2}" >/dev/null
}
sql() { "$REAL_DOCKER" exec -i "$LOAD_PROJECT-postgres" psql -XqtA -v ON_ERROR_STOP=1 -U postgres -d "$1"; }
redis() { "$REAL_DOCKER" exec "$LOAD_PROJECT-redis" redis-cli -e "$@"; }
running() { "$REAL_DOCKER" ps -aq --filter "name=^$LOAD_PROJECT-loadgenerator\$" | wc -l; }
until_running() {
  for _ in {1..100}; do [[ $("$REAL_DOCKER" ps -q --filter "name=^$LOAD_PROJECT-loadgenerator\$") ]] && return; sleep 0.1; done
  fail "가상 트래픽이 시작되지 않음"
}
order() { # order <회원 ID>
  sql order_db <<<"WITH o AS (INSERT INTO orders VALUES (gen_random_uuid(), '$1', gen_random_uuid(), 'PLACED', 100, now()) RETURNING id)
    INSERT INTO order_items SELECT id, 1, 'mug-white', 'x', 100, 1 FROM o"
}
# member <이메일>. 주문 두 건과 장바구니 기록이 있는 회원을 만든다.
member() {
  local id
  id=$(sql user_db <<<"INSERT INTO users (email, password_hash) VALUES ('$1', 'h') RETURNING id")
  sql user_db <<<"INSERT INTO sessions VALUES (sha256('$id'), '$id', now(), now() + interval '1 day')"
  order "$id" && order "$id"
  redis HSET "cart:user:$id" mug-white 1 >/dev/null
  redis SADD "cart:orders:$id" x >/dev/null
  last=$id
}
counts() {
  echo "$(sql user_db <<<"SELECT (SELECT count(*) FROM users), (SELECT count(*) FROM sessions)")" \
    "$(sql order_db <<<"SELECT (SELECT count(*) FROM orders), (SELECT count(*) FROM order_items)") $(redis DBSIZE)"
}
real_left() {
  equal "$1: 실제 회원과 주문, 장바구니만 남음" "$(counts)" "$real"
  equal "$1: 남은 컨테이너" "$(running)" 0
}

"$here/server/new-env.sh" "$repo/.env.example" >"$root/.env"
echo "LOADGENERATOR_IMAGE=x" >"$root/live/release.env"
cp "$here/compose.yaml" "$root/live/deploy/"
echo "MemAvailable: 2000000 kB" >"$LOAD_MEMINFO"
echo 1 >"$CTL/seconds" && echo 0 >"$CTL/code"

service redis --network none "$(image_of redis)" redis-server --save ''
service postgres --network none --env-file "$root/.env" --tmpfs /var/lib/postgresql \
  -v "$here/postgres/init.sh:/docker-entrypoint-initdb.d/init.sh:ro" "$(image_of postgres)" -c fsync=off
# 초기화 중에는 TCP로 접속할 수 없다.
for _ in {1..150}; do
  ready=$("$REAL_DOCKER" exec "$LOAD_PROJECT-postgres" psql -h 127.0.0.1 -U postgres -tAc "SELECT 1 FROM pg_roles WHERE rolname = 'monitor'" 2>/dev/null) || ready=''
  [[ $ready != 1 ]] || break
  sleep 0.2
done
cat "$repo"/services/user/migrations/*.sql | sql user_db
cat "$repo"/services/order/src/main/resources/migrations/*.sql | sql order_db

echo "== 시작하기 전에 거부"
load 2 prod
load 2 staging run
load 1 prod run
has "$work/out" "frontend가 실행 중이 아님"
service frontend --init --network none --entrypoint sleep "$FAKE_IMAGE" 600
echo "MemAvailable: 716000 kB" >"$LOAD_MEMINFO"
load 1 prod run
has "$work/out" "여유 메모리가 699MB뿐"
echo "MemAvailable: 716800 kB" >"$LOAD_MEMINFO" # 정확히 700MB
touch "$CTL/no-image" && load 1 prod run
has "$work/out" "이미지를 받지 못함"
rm "$CTL/no-image"
if grep -q ' run ' "$CTL/compose"; then fail "거부하지 않고 실행함"; fi

echo "== clean은 정확한 형식만 지움"
for email in load-a@example.com xload-1@test.invalid load-a-1@test.invalid.com load-a-1@testxinvalid load-a-1x@test.invalid \
  load-a@test.invalid load--1@test.invalid load-A-1@test.invalid load-a-b-1@test.invalid load-abcdefghijklmnopq-1@test.invalid \
  "load-a-1@test.invalid " " load-a-1@test.invalid" load-é-1@test.invalid load-a-١@test.invalid e2e-1@test.invalid \
  $'load-a-1@test.invalid\n' $'x\nload-a-1@test.invalid' real@example.com; do
  member "$email"
done
real=$(counts)
equal "실제 회원" "$real" "18|18 36|36 36"
load 0 prod clean
has "$work/out" "가상 회원 0명, 주문 0건, 장바구니 기록 0개"
real_left "가상 회원이 없음"
member load-a-1@test.invalid
member load-abcdefghijklmnop-123@test.invalid
load 0 prod clean
has "$work/out" "가상 회원 2명, 주문 4건, 장바구니 기록 4개"
real_left clean

echo "== run"
member load-r-1@test.invalid
LOAD_USERS=7 load 0 prod run
has "$work/out" "시작 "
has "$work/out" "결과: 끝"
has "$work/out" "가상 회원 1명"
real_left run
[[ $(grep ' run ' "$CTL/compose") == *"--no-deps --pull never"* ]] || fail "다른 서비스를 건드리는 옵션"
echo 1 >"$CTL/code" && load 1 prod run
real_left "실패율 초과"
echo 0 >"$CTL/code"

echo "== 동시 실행, 중단, 늦게 저장된 주문"
echo 300 >"$CTL/seconds"
"$here/load.sh" prod run >"$work/first" 2>&1 &
first=$!
until_running
load 1 prod run
has "$work/out" "이미 실행 중"
load 1 prod clean
has "$work/out" "가상 트래픽이 실행 중"
equal "다른 실행을 멈추지 않음" "$(running)" 1
member load-t-1@test.invalid
(sleep 3; order "$last") & # 멈춘 뒤에 저장되는 주문
late=$!
kill -TERM "$first"
code=0 && wait "$first" || code=$?
wait "$late"
equal "SIGTERM 종료 코드" "$code" 143
has "$work/first" "결과: 중단"
has "$work/first" "가상 회원 1명, 주문 3건"
real_left SIGTERM

echo "== Ctrl+C"
# 터미널처럼 프로세스 그룹 전체에 두 번 보낸다. 뒤에서 실행한 bash는 SIGINT를 무시하므로 되돌리고 시작한다.
python3 -c 'import os, signal, sys
os.setsid(); signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' \
  "$here/load.sh" prod run >"$work/first" 2>&1 &
first=$!
until_running
until grep -q 시작 "$work/first"; do sleep 0.1; done
member load-c-1@test.invalid
kill -INT -- "-$first" && sleep 0.5 && kill -INT -- "-$first"
code=0 && wait "$first" || code=$?
equal "Ctrl+C 종료 코드" "$code" 130
has "$work/first" "결과: 중단"
has "$work/first" "가상 회원 1명, 주문 2건"
real_left Ctrl+C

echo "== stop"
"$here/load.sh" prod run >"$work/first" 2>&1 &
first=$!
until_running
member load-s-1@test.invalid
load 0 prod stop
wait "$first" || fail "stop으로 끝난 run의 종료 코드"
has "$work/first" "가상 회원 1명, 주문 2건"
real_left stop
load 0 prod stop
has "$work/out" "실행 중인 가상 트래픽이 없음"

echo "== 강제로 끝남"
"$here/load.sh" prod run >"$work/first" 2>&1 &
first=$!
until_running
sleep 0.5
member load-k-1@test.invalid
kill -KILL "$first" && wait "$first" 2>/dev/null || true
equal "컨테이너가 남아 표시가 됨" "$(running)" 1
load 0 prod stop
has "$work/out" "가상 회원 1명, 주문 2건"
real_left SIGKILL

echo "== 정리하지 못함"
member load-d-1@test.invalid
"$REAL_DOCKER" stop "$LOAD_PROJECT-redis" >/dev/null
load 1 prod clean
load 1 prod run
has "$work/out" "Redis가 실행 중이 아님"
equal "회원이 남아 다시 찾을 수 있음" "$(sql user_db <<<"SELECT count(*) FROM users WHERE email = 'load-d-1@test.invalid'")" 1
"$REAL_DOCKER" start "$LOAD_PROJECT-redis" >/dev/null
sql order_db <<<"ALTER TABLE order_items RENAME TO away; CREATE VIEW order_items AS SELECT * FROM away GROUP BY 1, 2, 3, 4, 5, 6"
load 1 prod clean # 주문을 지우지 못하면 회원도 남긴다.
has "$work/out" "다시 실행하세요"
equal "주문을 못 지우면 회원도 남음" "$(sql user_db <<<"SELECT count(*) FROM users WHERE email = 'load-d-1@test.invalid'")" 1
sql order_db <<<"DROP VIEW order_items; ALTER TABLE away RENAME TO order_items"
load 0 prod clean
has "$work/out" "가상 회원 1명, 주문 2건"

[[ ! -e $CTL/violation ]] || { cat "$CTL/violation"; fail "다른 컨테이너에 접근하려 함"; }
cat "$work/first" "$CTL/compose" >>"$work/all-output"
while IFS= read -r secret; do
  if grep -qF -- "$secret" "$work/all-output"; then fail "비밀번호가 드러남"; fi
done < <(sed -n 's/^[A-Z_]*_PASSWORD=//p' "$root/.env")
if grep -q '@test.invalid' "$work/all-output"; then fail "이메일이 출력됨"; fi
echo "가상 트래픽 스크립트 테스트 통과 (${SECONDS}초)"
