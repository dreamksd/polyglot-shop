#!/usr/bin/env bash
# backup.sh 검사. 임시 HOME, 가짜 curl·systemctl·loginctl과 따로 띄운 PostgreSQL 컨테이너를 쓴다.
# backup.sh가 부르는 docker는 이 테스트가 만든 컨테이너만 다룰 수 있어 운영과 개발 환경에 닿지 않는다.
# 서로 영향이 없는 묶음은 DB를 따로 두고 동시에 실행한다: test_backup.sh [묶음...]
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
image=$(sed -n 's/^ *image: \(postgres:.*\)/\1/p' "$repo/deploy/compose.yaml")
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER
databases=(catalog_db user_db order_db)

if [[ -z ${LANE:-} ]]; then
  run=polyglot-backup-test-$$
  top=$(mktemp -d)
  # shellcheck disable=SC2329 # trap이 부른다.
  cleanup() {
    local ids pid
    trap '' HUP INT TERM # 정리하다가 다시 중단되면 컨테이너가 남는다.
    for pid in "${pids[@]}"; do kill -KILL -- "-$pid" 2>/dev/null || true; done
    wait 2>/dev/null || true
    ids=$(docker ps -aq --filter "label=$run")
    # shellcheck disable=SC2086
    [[ -z $ids ]] || docker rm -fv $ids >/dev/null
    rm -rf "$top"
  }
  pids=()
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
  docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null
  lanes=("$@")
  ((${#lanes[@]})) || lanes=(basic failures undo fail term kill)
  # setsid로 묶음마다 프로세스 그룹을 나눠, 중단하면 그 안에서 실행한 것까지 한꺼번에 끝낸다.
  for lane in "${lanes[@]}"; do
    mkdir "$top/$lane"
    LANE=$lane RUN=$run WORK=$top/$lane setsid "$here/test_backup.sh" >"$top/$lane.log" 2>&1 &
    pids+=($!)
  done
  code=0
  for i in "${!lanes[@]}"; do
    wait "${pids[i]}" || { code=1; echo "실패한 묶음: ${lanes[i]}"; }
    cat "$top/${lanes[i]}.log"
  done
  ((code == 0)) && echo "백업 스크립트 테스트 통과 (${SECONDS}초)"
  exit "$code"
fi

# --- 여기부터 묶음 하나

# shellcheck disable=SC2153 # 위에서 묶음마다 정해 넘긴다.
work=$WORK
export HOME=$work/home XDG_CONFIG_HOME=$work/home/.config CTL=$work/ctl PATH=$work/bin:$PATH
export BACKUP_PROJECT=$RUN-$LANE BACKUP_WAIT_SECONDS=60
root=$HOME/polyglot-shop-deploy
# 컨테이너를 켜고 끄는 일이 가장 느리다. 단계마다 되풀이하는 묶음은 frontend와 DB 서비스 하나만 둔다.
services=(productcatalog user order frontend)
[[ $LANE != fail && $LANE != term && $LANE != kill ]] || services=(user frontend)
mkdir -p "$work/bin" "$HOME" "$CTL"
touch "$CTL/ids" "$CTL/curl" "$CTL/args" "$work/all-output"

# 가짜 docker는 허락한 호출만 진짜 docker로 넘긴다.
# $CTL/hook이 있으면 <동작> <먼저 있어야 할 명령 또는 -> <글자>에 맞는 첫 호출에서 한 번 동작한다.
cat >"$work/bin/docker" <<'D'
#!/usr/bin/env bash
printf '%s\n' "${*//$'\n'/ }" >>"$CTL/args"
refuse() { echo "docker $*" >>"$CTL/violation"; echo "허락하지 않은 docker 호출" >&2; exit 1; }
[[ -n $BACKUP_PROJECT ]] || refuse "$@"
case "$1 ${2:-}" in
  "compose version") exit 0 ;;
  "volume inspect") exit 1 ;;
  "ps "*) [[ " $* " == *" --filter label=com.docker.compose.project=$BACKUP_PROJECT "* ]] || refuse "$@" ;;
  "exec "* | "stop "* | "start "* | "inspect "*)
    target=
    args=("${@:2}")
    for ((i = 0; i < ${#args[@]}; i++)); do
      case ${args[i]} in
        -e | -f) i=$((i + 1)) ;;
        -*) ;;
        *) target=${args[i]}; break ;;
      esac
    done
    [[ -n $target ]] && grep -qx "$target" "$CTL/ids" || refuse "$@"
    if [[ $1 == stop || $1 == start ]]; then
      for target in "${@:2}"; do grep -qx "$target" "$CTL/ids" || refuse "$@"; done
    fi
    ;;
  *) refuse "$@" ;;
esac
if [[ -f $CTL/hook ]]; then
  read -r action after pattern <"$CTL/hook"
  if [[ "$*" == *"$pattern"* && ($after == - || -e $CTL/seen-$after) ]]; then
    [[ $action == always-fail ]] || mv "$CTL/hook" "$CTL/hooked"
    case $action in
      fail | always-fail) echo "일부러 실패" >&2; exit 1 ;;
      lost) "$REAL_DOCKER" "$@"; exit 1 ;; # 실행됐지만 응답을 받지 못함
      cut) "$REAL_DOCKER" "$@" | head -c "$(($("$REAL_DOCKER" "$@" | wc -c) - 200))"; exit 0 ;;
      term) kill -TERM "$(<"$CTL/pid")" ;;
      kill) kill -KILL "$(<"$CTL/pid")" ;;
    esac
  fi
fi
touch "$CTL/seen-$1"
[[ $1 != exec || ! -e $CTL/fast ]] || exec "$CTL/agent/exec" "$@"
exec "$REAL_DOCKER" "$@"
D
# docker exec는 한 번에 CPU를 0.3초 가까이 쓴다. 테스트가 DB를 볼 때와, backup.sh를 수십 번 부르는 묶음에서는
# DB 컨테이너 안에 미리 띄운 셸에 같은 명령을 맡긴다. basic과 failures의 backup.sh는 진짜 docker exec를 쓴다.
mkdir "$CTL/agent"
cat >"$CTL/agent/exec" <<'D'
#!/usr/bin/env bash
# exec [-i] [-e 이름=값] <컨테이너> <명령...>
set -euo pipefail
cd "${BASH_SOURCE[0]%/*}"
id=$$ input=/dev/null
shift
{
  while [[ $1 == -* ]]; do
    case $1 in
      -e) printf 'export %q\n' "$2"; shift 2 ;;
      -i) input=$id.in; shift ;;
      *) echo "모르는 옵션: $1" >&2; exit 1 ;;
    esac
  done
  printf '%q ' "${@:2}"
} >"$id.cmd"
[[ $input == /dev/null ]] || cat >"$input"
mkfifo "$id.code"
echo "$id $input" >queue
read -r code <"$id.code"
cat "$id.out"
cat "$id.err" >&2
rm -f "$id".*
exit "$code"
D
cat >"$CTL/agent/serve" <<'D'
cd /agent
while read -r id input; do
  { bash "$id.cmd" <"$input" >"$id.out" 2>"$id.err"; echo $? >"$id.code"; } &
done <>queue
D
chmod +x "$CTL/agent/exec"
cat >"$work/bin/curl" <<'D'
#!/usr/bin/env bash
{ echo "args $*"; echo "stdin $(cat)"; } >>"$CTL/curl"
[[ ! -e $CTL/no-discord ]]
D
cat >"$work/bin/systemctl" <<'D'
#!/bin/sh
exit 0
D
cat >"$work/bin/loginctl" <<'D'
#!/bin/sh
echo yes
D
chmod +x "$work"/bin/*
for name in docker curl systemctl loginctl; do
  [[ $(command -v "$name") == "$work/bin/$name" ]] || { echo "가짜 $name이 쓰이지 않음" >&2; exit 1; }
done

fail() { echo "실패: $*" >&2; [[ ! -f $work/out ]] || sed 's/^/  | /' "$work/out" >&2; exit 1; }
equal() { [[ $2 == "$3" ]] || fail "$1: '$2' (기대값 '$3')"; }
has() { grep -qF -- "$2" "$1" || fail "$1에 '$2'가 없음"; }
sent() { grep -c '^args' "$CTL/curl" || true; }

# run <기대 종료 코드> [인자...]. 새 알림만 보도록 curl 기록을 비운다.
run() {
  local want=$1 code=0
  shift
  : >"$CTL/curl"
  rm -f "$CTL/hooked" "$CTL"/seen-*
  # 바깥의 2>/dev/null은 강제로 끝냈을 때 bash가 남기는 안내를 숨긴다.
  { bash -c 'echo $$ >"$CTL/pid"; exec "$0" "$@"' "$root/bin/backup.sh" "$@" >"$work/out" 2>&1 </dev/null || code=$?; } 2>/dev/null
  cat "$work/out" "$CTL/curl" >>"$work/all-output"
  equal "backup.sh $* 종료 코드" "$code" "$want"
}

container() { # container <서비스> <docker run 옵션과 이미지...>
  local id
  id=$("$REAL_DOCKER" run -d --init --label "$RUN" --label "com.docker.compose.project=$BACKUP_PROJECT" \
    --label "com.docker.compose.service=$1" --label com.docker.compose.oneoff=False --name "$BACKUP_PROJECT-$1" \
    --stop-signal KILL --health-interval 30s --health-start-period 30s --health-start-interval 0.3s "${@:2}")
  # backup.sh는 짧은 ID를 쓴다.
  printf '%s\n' "${id:0:12}" >>"$CTL/ids"
}
pg=$BACKUP_PROJECT-postgres
psql() { "$CTL/agent/exec" exec -i "$pg" psql -XqAt -v ON_ERROR_STOP=1 -h 127.0.0.1 "$@"; } # psql -U <계정> -d <DB> ...
admin() { psql -U postgres -d "$@"; }
await_healthy() { # await_healthy <개수>. 헬스체크가 있는 컨테이너는 DB와 서비스들이다.
  local deadline=$((SECONDS + 60))
  until (($("$REAL_DOCKER" ps -q --filter "label=com.docker.compose.project=$BACKUP_PROJECT" --filter health=healthy | wc -l) == $1)); do
    ((SECONDS < deadline)) || fail "컨테이너가 준비되지 않음"
    sleep 0.2
  done
}

start_db() {
  # 접속 제한 확인에는 비밀번호가 필요 없어 127.0.0.1은 이미지 기본값대로 비밀번호 없이 접속한다.
  container postgres -v "$CTL/agent:/agent" --env-file "$root/.env" --tmpfs /var/lib/postgresql -v "$repo/deploy/postgres/init.sh:/docker-entrypoint-initdb.d/init.sh:ro" \
    --health-cmd "test \"\$(psql -h 127.0.0.1 -U postgres -tAc \"SELECT 1 FROM pg_roles WHERE rolname = 'monitor'\")\" = 1" \
    "$image" -c fsync=off
  await_healthy 1
  mkfifo "$CTL/agent/queue"
  "$REAL_DOCKER" exec -d "$pg" bash /agent/serve
  cat "$repo"/services/productcatalog/migrations/*.sql | psql -U catalog -d catalog_db
  cat "$repo"/services/user/migrations/*.sql | psql -U user -d user_db
  cat "$repo"/services/order/src/main/resources/migrations/*.sql | psql -U order -d order_db
  psql -U user -d user_db -c "INSERT INTO users (email, password_hash) SELECT 'user' || n || '@test.invalid', 'hash' FROM generate_series(1, 200) n;
    INSERT INTO sessions SELECT sha256(id::text::bytea), id, now(), now() + interval '1 day' FROM users"
  psql -U order -d order_db -c "INSERT INTO orders SELECT gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 'PLACED', n * 100, now() FROM generate_series(1, 100) n;
    INSERT INTO order_items SELECT id, 1, 'mug-white', '화이트 머그컵', total_krw, 1 FROM orders"
}

# 가짜 서비스. 실제 서비스처럼 자기 계정으로 계속 접속해 있고, DB에 poison 표가 있으면 정상이 되지 않는다.
start_services() {
  local service db health
  for service in "${services[@]}"; do
    db=${service/productcatalog/catalog}
    health="psql -h 127.0.0.1 -U $db -d ${db}_db -tAc \"SELECT to_regclass('poison') IS NULL\" | grep -qx t"
    [[ $service != frontend ]] || db=monitor health="! psql -h 127.0.0.1 -U monitor -d order_db -tAc \"SELECT to_regclass('bad_frontend')\" | grep -q bad"
    container "$service" --network "container:$pg" --health-cmd "$health" --entrypoint sh "$image" -c \
      "while :; do psql -h 127.0.0.1 -U $db -d $([[ $db == monitor ]] && echo order_db || echo "${db}_db") -c 'SELECT pg_sleep(600)' >/dev/null 2>&1; sleep 0.3; done"
  done
  # 모니터링은 복원하는 동안에도 멈추지 않고 접속한다.
  container alloy --network "container:$pg" --entrypoint sh "$image" -c \
    "for d in ${databases[*]}; do while :; do psql -h 127.0.0.1 -U monitor -d \$d -c 'SELECT pg_sleep(600)' >/dev/null 2>&1; sleep 0.2; done & done; wait"
  await_healthy $((${#services[@]} + 1))
}

# DB 상태를 psql에 넘길 질문으로 쓴다. docker exec가 느려 한 번에 묻는다. sessions는 복원하면 비므로 따로 본다.
ask_content() {
  local pair
  for pair in catalog_db:products order_db:order_items order_db:orders user_db:users; do
    printf '\\c %s\n' "${pair%:*}"
    echo "SELECT '${pair/:/ }', count(*), md5(string_agg(t::text, '|' ORDER BY t::text)) FROM ${pair#*:} t;"
  done
}
ask_sessions() { printf '\\c user_db\nSELECT count(*) FROM sessions;\n'; }
ask_names() { echo "SELECT string_agg(datname, ' ' ORDER BY datname) FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres';"; }
ask_access() { # 소유자와 접속 권한
  local db
  echo "SELECT datname, datallowconn, datdba::regrole, (SELECT string_agg(a::text, ',' ORDER BY a::text) FROM unnest(datacl) a)
    FROM pg_database WHERE datname IN ('catalog_db', 'user_db', 'order_db') ORDER BY 1;"
  for db in "${databases[@]}"; do
    printf '\\c %s\n' "$db"
    echo "SELECT '$db', relname, relowner::regrole, relacl FROM pg_class WHERE relnamespace = 'public'::regnamespace ORDER BY relname;"
  done
}
ask_before_restore() {
  local db
  for db in "${databases[@]}"; do printf '\\c %s_before_restore\n' "$db"; done
  echo '\c user_db_before_restore'
  echo "SELECT 'before_restore', count(*), md5(string_agg(t::text, '|' ORDER BY t::text)) FROM users t;"
}
content() { ask_content | admin postgres; }
sessions() { ask_sessions | admin postgres; }
names() { ask_names | admin postgres; }
access() { ask_access | admin postgres; }
snapshot() { { ask_content; ask_sessions; ask_names; ask_access; ask_before_restore; } | admin postgres; }
running() { "$REAL_DOCKER" ps --filter "label=com.docker.compose.project=$BACKUP_PROJECT" --format '{{.Label "com.docker.compose.service"}}' | sort | paste -sd ' '; }
folders() { (cd "$root/backups" && find . -mindepth 1 -maxdepth 1 | sort | cut -c 3- | paste -sd ' '); }
latest() { "$root/bin/backup.sh" list | tail -n 1 | cut -d ' ' -f 1; }
ago() { date -d "$1 ago" +%Y%m%d-%H%M%S; }
change() {
  admin postgres <<'SQL'
\c user_db
DELETE FROM users WHERE id IN (SELECT id FROM users LIMIT 50);
INSERT INTO users (email, password_hash) VALUES ('late-' || gen_random_uuid() || '@test.invalid', 'h');
\c order_db
DELETE FROM order_items;
UPDATE orders SET total_krw = total_krw + 1;
\c catalog_db
UPDATE products SET price_krw = price_krw + 1;
SQL
}
login() { admin user_db -c "INSERT INTO sessions SELECT sha256(id::text::bytea), id, now(), now() + interval '1 day' FROM users"; }

all_services=$(printf '%s\n' alloy postgres "${services[@]}" | sort | paste -sd ' ')
plain="catalog_db order_db user_db"

echo "== [$LANE] 설치"
"$here/install.sh" "$work/origin.git" >"$work/out" 2>&1 || fail install
equal "DB가 없으면 백업하지 않음" "$(folders)" ""
sed -i 's|^DISCORD_WEBHOOK_URL=.*|DISCORD_WEBHOOK_URL=https://discord.example/secret-token|' "$root/.env"
start_db
start_services
original_access=$(access)
echo "== [$LANE] 준비 ${SECONDS}초"

lane_basic() {
  local first before safety changed one db other account

  "$here/install.sh" "$work/origin.git" >"$work/out" 2>&1 || fail "두 번째 install"
  first=$(latest)
  [[ -n $first ]] || fail "DB가 있는데 첫 백업을 하지 않음"
  "$here/install.sh" "$work/origin.git" >"$work/out" 2>&1 || fail "세 번째 install"
  equal "백업이 있으면 설치할 때 더 만들지 않음" "$(folders)" "$first"
  equal "폴더 권한" "$(stat -c %a "$root/backups" "$root/backups/$first" | paste -sd ' ')" "700 700"
  equal "파일" "$(cd "$root/backups/$first" && stat -c '%n %a' -- * | paste -sd ' ')" \
    "SHA256SUMS 600 catalog_db.dump 600 order_db.dump 600 user_db.dump 600"
  run 0
  equal "성공은 알리지 않음" "$(sent)" 0

  echo "== [$LANE] verify"
  before=$(content)
  run 0 verify
  has "$work/out" "user_db: sessions 200행, users 200행"
  has "$work/out" "확인 완료: $(latest)"
  equal "운영 DB는 그대로" "$(content) $(sessions)" "$before 200"
  equal "임시 DB가 남지 않음" "$(names)" "$plain"
  run 1 verify 20200101-000000

  echo "== [$LANE] 거부와 취소"
  change
  changed=$(content)
  run 1 restore
  run 1 restore ../../etc --yes
  run 1 restore "$first" postgres --yes
  run 1 restore "$first" # 확인 문구가 없음
  has "$work/out" "취소함"
  if echo yes | "$root/bin/backup.sh" restore "$first" >"$work/out" 2>&1; then fail "다른 문구로 진행함"; fi
  equal "바뀐 것이 없음" "$(content) $(names) $(running)" "$changed $plain $all_services"

  echo "== [$LANE] 세 DB 복원"
  echo "$first" | "$root/bin/backup.sh" restore "$first" >"$work/out" 2>&1 || fail "복원"
  safety=$(latest)
  equal "백업 시점과 같음" "$(content)" "$before"
  equal "세션을 모두 지움" "$(sessions)" 0
  equal "소유자와 권한" "$(access)" "$original_access"
  equal "서비스가 켜짐" "$(running)" "$all_services"
  equal "이전 DB를 남김" "$(names)" "catalog_db catalog_db_before_restore order_db order_db_before_restore user_db user_db_before_restore"
  equal "이전 DB의 내용" "$(admin user_db_before_restore -c "SELECT count(*) FROM users")" 151
  has "$work/out" "restore $safety"
  has "$work/out" "docker exec $pg dropdb -U postgres user_db_before_restore"
  [[ ! -e $root/restoring ]] || fail "복원 표시가 남음"
  for db in "${databases[@]}"; do
    for account in catalog user order monitor; do
      other=0
      psql -U "$account" -d "$db" -c "SELECT 1" >/dev/null 2>&1 || other=1
      if [[ $account == "${db%_db}" || $account == monitor ]]; then
        equal "$account의 $db 접속" "$other" 0
      else
        equal "$account의 $db 접속 거부" "$other" 1
      fi
    done
  done
  psql -U user -d user_db -c "INSERT INTO users (email, password_hash) VALUES ('new@test.invalid', 'h'); CREATE TABLE later (); DROP TABLE later" ||
    fail "서비스 계정으로 쓰지 못함"
  psql -U order -d order_db -c "UPDATE orders SET cart_cleared_at = now()"
  psql -U catalog -d catalog_db -c "UPDATE products SET name = name"
  if psql -U monitor -d user_db -c "SELECT * FROM users" >/dev/null 2>&1; then fail "monitor가 내용을 읽음"; fi

  echo "== [$LANE] 한 DB만 복원, 되돌리기"
  one=$(content | grep -v ^user_db)
  run 0 restore "$safety" user_db user_db --yes
  equal "고른 DB만 바뀜" "$(content)" "$(printf '%s\n' "$one" "$(grep user_db <<<"$changed")" | sort)"
  equal "이전 DB는 하나만" "$(names)" "catalog_db catalog_db_before_restore order_db order_db_before_restore user_db user_db_before_restore"
  equal "가장 최근의 이전 DB" "$(admin user_db_before_restore -c "SELECT count(*) FROM users WHERE email = 'new@test.invalid'")" 1
  equal "복원은 알리지 않음" "$(sent)" 0

  echo "== [$LANE] 꺼 둔 서비스"
  "$REAL_DOCKER" stop "$BACKUP_PROJECT-frontend" "$BACKUP_PROJECT-user" >/dev/null
  run 0 restore "$first" --yes
  equal "일부러 꺼 둔 서비스는 켜지 않음" "$(running)" "alloy order postgres productcatalog"
}

lane_failures() {
  local good old1 old2 edge other before

  echo "== [$LANE] 백업 실패"
  run 0
  good=$(latest)
  old1=$(ago '8 days') old2=$(ago '30 days') edge=$(ago '167 hours')
  other="99999999-000000 20200101-000000.keep my-backup"
  for name in $old1 $old2 $edge $other; do cp -a "$root/backups/$good" "$root/backups/$name"; done
  before=$(folders)
  for hook in "fail - pg_dump -U postgres -Fc --lock-wait-timeout=60s order_db" "cut - pg_dump" "fail - pg_restore" "term - user_db"; do
    echo "$hook" >"$CTL/hook"
    run "$([[ $hook == term* ]] && echo 143 || echo 1)"
    [[ -e $CTL/hooked ]] || fail "쓰이지 않은 조건: $hook"
    equal "$hook: 폴더는 그대로" "$(folders)" "$before"
    equal "$hook: 알림 한 번" "$(sent)" 1
    has "$CTL/curl" "[백업 실패] polyglot-shop - "
  done
  has "$CTL/curl" "중단됨(SIGTERM)"
  echo "always-fail - ps" >"$CTL/hook"
  BACKUP_WAIT_SECONDS=1 run 1
  rm "$CTL/hook"
  equal "DB가 없음" "$(sent) $(folders)" "1 $before"
  has "$CTL/curl" "DB에 접속하지 못함"

  echo "== [$LANE] 강제로 끝난 백업과 보관"
  echo "kill - order_db" >"$CTL/hook"
  run 137
  [[ $(folders) == *.tmp* ]] || fail "강제로 끝난 흔적이 없음"
  run 0
  # shellcheck disable=SC2086 # 이름마다 나눈다.
  equal "7일이 지난 것과 미완성만 지움" "$(folders)" \
    "$(printf '%s\n' $other "$edge" "$good" "$(latest)" | sort | paste -sd ' ')"
  # 복원할 때 만드는 백업은 오래된 백업을 지우지 않는다. 지금 복원하는 백업일 수 있다.
  cp -a "$root/backups/$good" "$root/backups/$old2"
  run 0 restore "$old2" catalog_db --yes
  [[ -d $root/backups/$old2 ]] || fail "복원한 백업을 지움"

  echo "== [$LANE] 손상된 백업"
  before="$(content) $(names) $(folders)"
  printf x | dd of="$root/backups/$good/user_db.dump" bs=1 seek=3000 conv=notrunc status=none
  : >"$CTL/args"
  run 1 restore "$good" --yes
  has "$work/out" "손상된 백업: $good/user_db.dump"
  run 1 verify "$good"
  truncate -s -100 "$root/backups/$old2/order_db.dump"
  run 1 restore "$old2" order_db --yes
  rm "$root/backups/$old2/SHA256SUMS"
  run 1 restore "$old2" catalog_db --yes
  equal "시작하지 않음" "$(content) $(names) $(folders)" "$before"
  if grep -qE '^(stop|start) |CREATE DATABASE' "$CTL/args"; then fail "손상된 백업으로 시작함"; fi

  echo "== [$LANE] check"
  rm -r "$root/backups/$edge" "$root/backups/$old2"
  run 0 check
  equal "새 백업이 있으면 조용함" "$(sent)" 0
  for name in $(folders); do [[ " $other " == *" $name "* ]] || rm -r "$root/backups/$name"; done
  mkdir "$root/backups/$(ago '25 hours')" && run 0 check
  equal "25시간" "$(sent)" 0
  rm -r "$root/backups/$(latest)" && mkdir "$root/backups/$(ago '27 hours')"
  touch "$CTL/no-discord" && run 0 check
  rm "$CTL/no-discord" && run 0 check
  equal "전송에 실패한 알림은 다시 보냄" "$(sent)" 1
  has "$CTL/curl" "[백업 지연]"
  run 0 check
  equal "한 번만 알림" "$(sent)" 0
  run 0 && run 0 check
  equal "새 백업 뒤 조용함" "$(sent) $([[ -e $root/backup-check ]] && echo 남음)" "0 "
  for name in $(folders); do [[ " $other " == *" $name "* ]] || rm -r "$root/backups/$name"; done
  mkdir "$root/backups/$(ago '27 hours')" && run 0 check
  equal "초기화된 뒤 다시 알림" "$(sent)" 1
  rm -r "$root/backups/$(latest)" "$root/backup-check"
  run 0 check
  equal "백업이 없는 새 서버는 26시간 기다림" "$(sent)" 0
  echo "$(($(date +%s) - 27 * 3600)) 0" >"$root/backup-check"
  run 0 check && has "$CTL/curl" "마지막 백업: 없음"
  run 0 check
  equal "없을 때도 한 번만" "$(sent)" 0

  echo "== [$LANE] 배포와 동시 실행"
  exec 8>>"$root/lock" && flock 8
  run 0 check
  (sleep 1; flock -u 8) &
  run 0
  wait $!
  exec 8>&-
}

# 복원의 모든 단계에서 <동작>을 일으킨다. 확정하기 전이면 원래 데이터, 뒤면 복원된 데이터여야 하고
# 어느 쪽이든 서비스가 켜지고 임시 DB, 미완성 백업, 복원 표시가 남지 않아야 한다.
lane_steps() {
  local action=$1 good target original state stage after expected code how
  run 0
  good=$(latest)
  # 앞선 복원이 남긴 이전 DB도 실패하면 그대로여야 한다.
  change
  run 0 restore "$good" --yes
  target=$(snapshot | grep -v ^before_restore)
  change && login
  original=$(snapshot)
  equal "소유자와 권한" "$(access)" "$original_access"

  local stages=(
    "original - pg_dump -U postgres -Fc --lock-wait-timeout=60s user_db"
    "original - CREATE DATABASE \"order_db_restoring\""
    "original - --exit-on-error -d user_db_restoring"
    "original - TRUNCATE"
    "original - stop"
    "original - RENAME TO \"catalog_db_replaced\""
    "original - start"
    "original start --filter health=healthy"
    "finish - RENAME TO \"catalog_db_outdated\""
    "restored - DROP DATABASE IF EXISTS \"catalog_db_outdated\""
  )
  for stage in "${stages[@]}"; do
    read -r expected after stage <<<"$stage"
    echo "== [$LANE] ${SECONDS}초 $stage"
    # 확정하는 명령이 실패하면 되돌리고, 신호를 받았으면 명령은 끝났으므로 복원된 것이다.
    if [[ $expected == finish ]]; then
      expected=restored
      [[ $action != fail ]] || expected=original
    fi
    code=1
    [[ $action != term ]] || code=143
    [[ $action != kill ]] || code=137
    how=$action
    # 이름 변경은 다시 시도하므로 계속 실패하게 한다. 되돌리는 명령은 글자가 달라 걸리지 않는다.
    [[ $action != fail || $stage != RENAME* ]] || how=always-fail
    # 상태 조회 한 번의 실패는 다시 확인하면 되므로 복원이 성공한다.
    [[ $action != fail || $stage != *health* ]] || { expected=restored code=0; }
    echo "$how $after $stage" >"$CTL/hook"
    run "$code" restore "$good" --yes
    [[ -e $CTL/hooked || $how == always-fail ]] || fail "쓰이지 않은 조건: $stage"
    rm -f "$CTL/hook"
    if [[ $action == kill ]]; then
      [[ -e $root/restoring ]] || fail "복원 표시가 없음"
      # 끝난 프로세스가 시킨 명령이 lock을 쥐고 있을 수 있다. 실제로는 1분마다 다시 확인한다.
      until [[ ! -e $root/restoring ]]; do run 0 check; done
      has "$CTL/curl" "[중단된 복원을 정리함]"
    fi
    # DB 상태는 한 번에 읽는다: 내용, 세션 수, 그전 복원의 이전 DB, 소유자와 권한, DB 목록
    state=$(snapshot)
    if [[ $expected == original ]]; then
      equal "원래 데이터, 세션, 그전 복원의 이전 DB" "$state" "$original"
      ((code == 137)) || has "$CTL/curl" "[복원 실패, 원래 데이터 유지]"
    else
      equal "복원된 데이터와 빈 세션" "$(grep -v ^before_restore <<<"$state")" "$target"
    fi
    equal "알림 횟수" "$(sent)" "$((code == 0 ? 0 : 1))"
    equal "서비스" "$(running)" "$all_services"
    await_healthy $((${#services[@]} + 1))
    [[ ! -e $root/restoring && $(folders) != *.tmp* ]] || fail "임시 파일이 남음"
    if [[ $expected == restored ]]; then # 다음 단계를 위해 다시 바꾼다.
      change && login
      original=$(snapshot)
    fi
  done
}

lane_undo() {
  local original poisoned
  echo "== [$LANE] 새 DB로 서비스가 정상이 되지 않음"
  psql -U user -d user_db -c "CREATE TABLE poison ()"
  run 0
  poisoned=$(latest)
  psql -U user -d user_db -c "DROP TABLE poison"
  change
  original=$(content)
  # 정상인 서비스도 컴퓨터가 바쁘면 몇 초 걸리므로 기다리는 시간을 너무 줄이지 않는다.
  BACKUP_WAIT_SECONDS=20 run 1 restore "$poisoned" --yes
  equal "원래 데이터로 되돌림" "$(content) $(names) $(running)" "$original $plain $all_services"
  has "$CTL/curl" "[복원 실패, 원래 데이터 유지] polyglot-shop - 복원한 DB로 서비스가 정상이 되지 않음: user"
  rm -r "$root/backups/$poisoned"

  echo "== [$LANE] 교체했지만 응답을 받지 못함"
  run 0
  echo "lost - RENAME TO \"catalog_db_replaced\"" >"$CTL/hook"
  run 1 restore "$(latest)" --yes
  equal "원래 데이터로 되돌림" "$(content) $(names) $(running)" "$original $plain $all_services"

  echo "== [$LANE] 되돌리기까지 실패"
  echo "always-fail - stop" >"$CTL/hook"
  run 1 restore "$(latest)" catalog_db --yes
  rm "$CTL/hook"
  equal "서비스를 멈추지 못해도 원래 데이터" "$(content) $(running)" "$original $all_services"
  echo "always-fail - start" >"$CTL/hook"
  run 1 restore "$(latest)" --yes
  has "$CTL/curl" "[복원 실패, 정리하지 못함]"
  equal "한 번 알림" "$(sent)" 1
  run 1 check
  equal "같은 문제를 다시 알리지 않음" "$(sent)" 0
  run 1
  has "$CTL/curl" "[백업 실패] polyglot-shop - 중단된 복원을 정리하지 못함"
  rm "$CTL/hook"
  run 0 check
  equal "다음 주기에 정리" "$(content) $(names) $(running)" "$original $plain $all_services"
  has "$CTL/curl" "[중단된 복원을 정리함] polyglot-shop - 원래 데이터를 유지함"

  echo "== [$LANE] 확정한 뒤 frontend가 정상이 되지 않음"
  psql -U order -d order_db -c "CREATE TABLE bad_frontend ()"
  run 0
  psql -U order -d order_db -c "DROP TABLE bad_frontend"
  original=$(content)
  change
  BACKUP_WAIT_SECONDS=20 run 1 restore "$(latest)" --yes
  equal "복원된 데이터" "$(content) $(running)" "$original $all_services"
  equal "알림 한 번" "$(sent)" 1
  has "$CTL/curl" "[복원했지만 확인 필요] polyglot-shop - 복원했지만 정상이 아닌 서비스가 있음: frontend"
}

lane_fail() { lane_steps fail; }

lane_term() { lane_steps term; }

lane_kill() {
  local before
  run 0
  before="$(content) $(sessions)"
  echo "== [$LANE] verify 도중"
  for action in term kill; do
    echo "$action - --exit-on-error -d order_db_verify" >"$CTL/hook"
    run "$([[ $action == term ]] && echo 143 || echo 137)" verify
    until [[ ! -e $root/restoring ]]; do run 0 check; done
    equal "verify $action" "$(content) $(sessions) $(names) $(running) $(sent)" "$before $plain $all_services 0"
  done
  lane_steps kill
}

[[ $LANE == basic || $LANE == failures ]] || touch "$CTL/fast"
"lane_$LANE"

echo "== [$LANE] ${SECONDS}초, 비밀 값과 접근 범위"
[[ ! -e $CTL/violation ]] || { cat "$CTL/violation"; fail "다른 컨테이너에 접근하려 함"; }
while IFS= read -r secret; do
  if grep -qF -- "$secret" "$work/all-output" "$CTL/args"; then fail "비밀번호가 드러남"; fi
done < <(sed -n 's/^[A-Z_]*_PASSWORD=//p' "$root/.env")
if [[ $(grep -v '^stdin url = ' "$work/all-output") == *secret-token* ]] || grep -qF secret-token "$CTL/args"; then
  fail "웹훅 주소가 드러남"
fi
if grep -q '@test.invalid' "$work/all-output"; then fail "이메일이 출력됨"; fi
echo "== [$LANE] 통과 (${SECONDS}초)"
