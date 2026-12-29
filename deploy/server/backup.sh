#!/usr/bin/env bash
# DB 백업과 복원. install.sh가 ~/polyglot-shop-deploy/bin/에 설치하고 systemd 타이머가 매일 실행한다.
#   backup.sh                               세 DB를 backups/<YYYYMMDD-HHMMSS>/에 저장하고 7일이 지난 백업을 지운다.
#   backup.sh list                          백업 목록과 크기
#   backup.sh verify [이름]                 임시 DB에 복원해 확인하고 지운다. 기본은 최신 백업
#   backup.sh restore <이름> [DB...] [--yes]  실제로 복원한다. 기본은 세 DB 모두
#   backup.sh check                         최신 백업이 26시간보다 오래되면 한 번 알리고, 강제로 끝난 복원을 정리한다.
#
# 복원은 새 DB를 다 만든 뒤 이름만 바꾼다. 바꾸는 일은 트랜잭션 하나라 일부만 바뀌지 않는다.
#   <DB>_restoring       만드는 중인 새 DB
#   <DB>_replaced        교체했지만 아직 확정하지 않은 원래 DB. 이것이 있으면 언제든 되돌린다.
#   <DB>_before_restore  확정한 뒤 남겨 두는 원래 DB
#   <DB>_outdated        그전 복원이 남긴 DB. 확정한 뒤 지운다.
set -euo pipefail
umask 077 # 백업에는 이메일과 비밀번호 해시가 들어 있다.

root=$HOME/polyglot-shop-deploy
project=${BACKUP_PROJECT:-polyglot-shop} # 시험할 때만 바꾼다.
wait=${BACKUP_WAIT_SECONDS:-120}         # DB와 서비스가 준비되기를 기다리는 시간
backups=$root/backups
marker=$root/restoring # 복원이나 확인을 하는 동안만 있다: 단계, 멈춘 서비스, 알림 여부
databases=(catalog_db user_db order_db)
keep_days=7

mode='' reason='' tmp='' pg='' created=''
state='' services='' notified=''

# shellcheck source=deploy/server/notify.sh
. "$root/bin/notify.sh"
die() { reason=$*; echo "$*" >&2 || true; exit 1; }

on_exit() {
  local code=$?
  trap '' HUP INT TERM PIPE # 정리하는 동안 다시 중단되지 않게 한다.
  set +e
  [[ -z $tmp ]] || rm -rf "$tmp"
  ((code != 0)) || exit 0
  reason=${reason:-예상하지 못한 오류}
  case $mode in
    backup) notify "백업 실패" "" "$reason" ;;
    verify)
      [[ -z $state ]] || recover || log "임시 DB를 지우지 못함. 1분 안에 다시 시도"
      ;;
    restore)
      if [[ -z $state ]]; then # 아직 아무것도 바꾸지 않았거나, 이미 다 끝냈다.
        [[ $outcome != restored ]] || notify "복원했지만 확인 필요" "" "$reason"
      elif ! recover; then
        send "복원 실패, 정리하지 못함" "" "$reason. 1분마다 다시 시도" && notified=1 && save_state
      elif [[ $outcome == restored ]]; then
        notify "복원했지만 확인 필요" "" "$reason"
      else
        notify "복원 실패, 원래 데이터 유지" "" "$reason${unhealthy:+ / 정상이 아닌 서비스:$unhealthy}"
      fi
      ;;
  esac
  exit "$code"
}
trap on_exit EXIT
trap '' PIPE # 출력을 받던 터미널이 끊겨도 하던 일은 끝까지 한다.
trap 'reason="중단됨(SIGHUP)"; exit 129' HUP
trap 'reason="중단됨(SIGINT)"; exit 130' INT
trap 'reason="중단됨(SIGTERM)"; exit 143' TERM

# --- 백업 폴더

# taken_at <이름>. 백업 이름이 아니면 1
taken_at() {
  [[ $1 =~ ^([0-9]{8})-([0-9]{2})([0-9]{2})([0-9]{2})$ ]] || return 1
  date -d "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}:${BASH_REMATCH[3]}:${BASH_REMATCH[4]}" +%s 2>/dev/null
}

# 오래된 순서로 완성된 백업의 이름을 출력한다.
names() {
  local path
  for path in "$backups"/*; do
    [[ ! -d $path || -L $path ]] || ! taken_at "${path##*/}" >/dev/null || echo "${path##*/}"
  done
}

list() {
  local name found
  found=$(names)
  [[ -n $found ]] || { echo "백업이 없음" >&2; return 0; }
  while IFS= read -r name; do
    echo "$name  $(du -sh "$backups/$name" | cut -f 1)"
  done <<<"$found"
}

prune() {
  local name now latest failed=""
  now=$(date +%s) latest=$(names | tail -n 1)
  while IFS= read -r name; do
    [[ -n $name && $name != "$latest" ]] || continue
    ((now - $(taken_at "$name") > keep_days * 86400)) || continue
    rm -rf "${backups:?}/$name" || failed+=" $name"
  done < <(names)
  [[ -z $failed ]] || notify "오래된 백업을 지우지 못함" "" "$failed"
}

# intact <이름> <DB...>. 저장할 때 끝까지 읽어 본 그 파일인지 확인한다.
intact() {
  local dir=$backups/$1 db
  shift
  for db in "$@"; do
    (cd "$dir" && grep -sx "[0-9a-f]*  $db\.dump" SHA256SUMS | sha256sum --check --status 2>/dev/null) ||
      { reason="손상된 백업: ${dir##*/}/$db.dump"; return 1; }
  done
}

# 강제로 끝난 백업이 남긴 미완성 폴더를 지운다. lock을 잡고 부른다.
sweep() {
  local path name
  for path in "$backups"/*.tmp; do
    name=${path##*/}
    ! taken_at "${name%.tmp}" >/dev/null || rm -rf "$path"
  done
}

# save. 세 DB를 저장하고 created에 이름을 남긴다. 완성되기 전에는 이름이 .tmp로 끝난다.
save() {
  local db name
  sweep
  name=$(date +%Y%m%d-%H%M%S)
  while [[ -e $backups/$name ]]; do
    sleep 0.2
    name=$(date +%Y%m%d-%H%M%S)
  done
  tmp=$backups/$name.tmp
  mkdir -p "$tmp" || { reason="백업 폴더를 만들지 못함"; return 1; }
  for db in "${databases[@]}"; do
    docker exec "$pg" pg_dump -U postgres -Fc --lock-wait-timeout=60s "$db" >"$tmp/$db.dump" ||
      { reason="$db를 저장하지 못함"; return 1; }
    # 목록(--list)은 앞부분에만 있어 뒤가 잘린 파일을 놓친다. 데이터까지 모두 읽는다.
    docker exec -i "$pg" pg_restore -f /dev/null <"$tmp/$db.dump" || { reason="저장한 $db를 읽지 못함"; return 1; }
  done
  # 이름을 바꾼 직후 서버가 꺼져도 내용이 남도록 디스크에 먼저 쓴다.
  if ! { (cd "$tmp" && sha256sum -- *.dump >SHA256SUMS && sync -- * .) &&
    mv -T "$tmp" "$backups/$name" && sync "$backups"; }; then
    reason="백업을 디스크에 쓰지 못함"
    return 1
  fi
  tmp='' created=$name
}

# --- DB와 컨테이너

# containers [docker ps 옵션]. <서비스> <ID>를 한 줄씩 출력한다. 기본은 실행 중인 것만
containers() {
  docker ps "$@" --filter "label=com.docker.compose.project=$project" --filter label=com.docker.compose.oneoff=False \
    --format '{{.Label "com.docker.compose.service"}} {{.ID}}'
}

# id_of <서비스> <containers의 출력>
id_of() { sed -n "s/^$1 //p" <<<"$2" | head -n 1; }

# sql <DB> <psql 인자...>
sql() {
  docker exec -e PGOPTIONS="-c lock_timeout=10s -c client_min_messages=warning" "$pg" \
    psql -XqAt -v ON_ERROR_STOP=1 -U postgres -d "$@"
}

# 서버가 막 켜졌다면 DB가 준비되기를 기다린다. 처음 만드는 중인 DB는 healthy가 아니다.
find_db() {
  local deadline=$((SECONDS + wait))
  until pg=$(id_of postgres "$(containers --filter health=healthy)") && [[ -n $pg ]] && sql postgres -c "SELECT 1" >/dev/null 2>&1; do
    ((SECONDS < deadline)) || { reason="DB에 접속하지 못함"; return 1; }
    sleep 1
  done
}

# rename <이전 이름:새 이름...>. 한 트랜잭션에서 모두 바꾼다. 접속이 있으면 바꿀 수 없으므로
# 새 접속을 잠시 막고 남은 접속을 끊는다. 도중에 끝나면 recover가 접속을 다시 연다.
rename() {
  local pair block="" change="" quoted="" try
  for pair in "$@"; do
    block+="ALTER DATABASE \"${pair%:*}\" ALLOW_CONNECTIONS false; "
    change+="ALTER DATABASE \"${pair%:*}\" RENAME TO \"${pair#*:}\"; ALTER DATABASE \"${pair#*:}\" ALLOW_CONNECTIONS true; "
    quoted+="${quoted:+, }'${pair%:*}'"
  done
  for try in 1 2 3; do
    ! sql postgres -c "$block" \
      -c "SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE datname IN ($quoted)" \
      -c "BEGIN; $change COMMIT;" >/dev/null || return 0
    sleep "$try"
  done
  return 1
}

# load <백업> <DB> <새 DB>. 새 DB를 만들어 복원하고 deploy/postgres/init.sh와 같은 소유자와 권한을 준다.
load() {
  local errors
  sql postgres -c "DROP DATABASE IF EXISTS \"$3\" WITH (FORCE)" \
    -c "CREATE DATABASE \"$3\" OWNER \"${2%_db}\" TEMPLATE template0" \
    -c "REVOKE CONNECT, TEMPORARY ON DATABASE \"$3\" FROM PUBLIC" \
    -c "GRANT CONNECT ON DATABASE \"$3\" TO monitor" || { reason="$2의 새 DB를 만들지 못함"; return 1; }
  # 오류의 나머지 줄에는 저장된 값이 들어갈 수 있어 첫 줄만 보인다.
  errors=$(docker exec -i "$pg" pg_restore -U postgres --exit-on-error -d "$3" <"$backups/$1/$2.dump" 2>&1 >/dev/null) ||
    { grep '^pg_restore: error:' <<<"$errors" >&2; reason="$2를 복원하지 못함"; return 1; }
}

save_state() {
  printf '%s\n' "$state" "$services" "$notified" >"$marker.new" && sync "$marker.new" && mv "$marker.new" "$marker"
}

stop_services() {
  local service id found ids=()
  found=$(containers) || return 1
  # 새 요청이 들어오지 않게 frontend부터 멈춘다.
  id=$(id_of frontend "$found")
  [[ -z $id ]] || docker stop "$id" >/dev/null || return 1
  for service in order user productcatalog; do
    id=$(id_of "$service" "$found")
    [[ -z $id ]] || ids+=("$id")
  done
  ((${#ids[@]} == 0)) || docker stop "${ids[@]}" >/dev/null
}

# start_services <서비스...>. 시작한 뒤 healthy가 될 때까지 기다리고, 안 된 서비스를 unhealthy에 남긴다.
unhealthy=
start_services() {
  local service id found ids=() deadline=$((SECONDS + wait))
  unhealthy=
  (($#)) || return 0
  found=$(containers -a) || return 1
  for service in "$@"; do
    id=$(id_of "$service" "$found")
    [[ -z $id ]] || ids+=("$id") # 그사이 지워진 컨테이너는 unhealthy에 남는다.
  done
  ((${#ids[@]} == 0)) || docker start "${ids[@]}" >/dev/null || return 1
  while :; do
    found=$(containers --filter health=healthy) || found=
    unhealthy=
    for service in "$@"; do
      [[ -n $(id_of "$service" "$found") ]] || unhealthy+=" $service"
    done
    [[ -n $unhealthy ]] && ((SECONDS < deadline)) || return 0
    sleep 0.2
  done
}

# recover. 복원이 어느 단계에서 끝났든 DB와 서비스를 정리한다. 여러 번 실행해도 된다.
# 확정하기 전이면 원래 DB로 되돌린다(outcome=original). 확정했으면 새 DB를 쓴다(restored).
outcome=
recover() {
  local existing db name pairs=() list=() drops=()
  outcome=original
  find_db && existing=$(sql postgres -c "SELECT datname FROM pg_database") || return 1
  for db in "${databases[@]}"; do
    ! grep -qx "${db}_replaced" <<<"$existing" || pairs+=("$db:${db}_restoring" "${db}_replaced:$db")
  done
  if ((${#pairs[@]})); then
    stop_services && rename "${pairs[@]}" || return 1
  elif [[ $state == finishing ]]; then
    outcome=restored
  fi
  existing=$(sql postgres -c "SELECT datname FROM pg_database
    WHERE NOT datallowconn AND datname ~ '^(catalog|user|order)_db'") || return 1
  for name in $existing; do
    sql postgres -c "ALTER DATABASE \"$name\" ALLOW_CONNECTIONS true" || return 1
  done
  read -ra list <<<"$services"
  start_services "${list[@]}" || return 1
  for db in "${databases[@]}"; do
    for name in "${db}_restoring" "${db}_verify" "${db}_outdated"; do
      drops+=(-c "DROP DATABASE IF EXISTS \"$name\" WITH (FORCE)")
    done
  done
  sql postgres "${drops[@]}" || return 1
  rm -f "$marker"
}

# 앞선 복원이 강제로 끝났으면(SIGKILL, 정전) 먼저 정리한다.
settle() {
  local result="원래 데이터를 유지함"
  [[ -e $marker ]] || return 0
  sweep
  { read -r state; read -r services; read -r notified; } <"$marker" || true
  if ! recover; then
    [[ -n $notified ]] || ! send "중단된 복원을 정리하지 못함" "" "${reason:-DB나 서비스 오류}. 1분마다 다시 시도" ||
      { notified=1 && save_state; }
    reason="중단된 복원을 정리하지 못함"
    return 1
  fi
  [[ $outcome == original ]] || result="복원된 데이터를 사용함"
  [[ $state == verify ]] || notify "중단된 복원을 정리함" "" "$result${unhealthy:+ / 정상이 아닌 서비스:$unhealthy}"
  state='' services='' notified='' outcome=''
}

# 배포와 같은 lock을 쓴다.
prepare() {
  flock -w 900 9 || die "실행 중인 배포나 백업이 끝나지 않음"
  settle || die "$reason"
  find_db || die "$reason"
}

# --- 명령

backup() {
  mode=backup
  prepare
  save || die "$reason"
  log "백업 완료: $created"
  prune
}

verify() {
  local name=${1:-} db counts
  mode=verify
  prepare
  name=${name:-$(names | tail -n 1)}
  [[ -n $name ]] || die "백업이 없음"
  taken_at "$name" >/dev/null && [[ -d $backups/$name ]] || die "없는 백업: $name"
  intact "$name" "${databases[@]}" || die "$reason"
  state=verify
  save_state || die "상태를 기록하지 못함"
  for db in "${databases[@]}"; do
    load "$name" "$db" "${db}_verify" || die "$reason"
    # 표마다 행 수를 센다.
    counts=$(sql "${db}_verify" -c "SELECT string_agg(format('%s %s행', relname,
      (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', schemaname, relname), false, true, '')))[1]),
      ', ' ORDER BY relname) FROM pg_stat_user_tables") || die "$db의 행 수를 세지 못함"
    log "$db: ${counts:-표 없음}"
  done
  recover || die "임시 DB를 지우지 못함"
  state=
  log "확인 완료: $name"
}

restore() {
  local name="" yes="" arg db service answer safety found existing chosen=() swap=() confirm=() backends=() gates=()
  mode=restore
  for arg in "$@"; do
    case $arg in
      --yes) yes=1 ;;
      -*) usage ;;
      *) if [[ -z $name ]]; then name=$arg; else
        [[ " ${databases[*]} " == *" $arg "* ]] || die "모르는 DB: $arg (${databases[*]})"
        chosen+=("$arg")
      fi ;;
    esac
  done
  [[ -n $name ]] || usage
  taken_at "$name" >/dev/null && [[ -d $backups/$name ]] || die "없는 백업: $name"
  ((${#chosen[@]})) || chosen=("${databases[@]}")
  mapfile -t chosen < <(printf '%s\n' "${chosen[@]}" | sort -u)

  prepare
  intact "$name" "${chosen[@]}" || die "$reason"
  existing=$(sql postgres -c "SELECT datname FROM pg_database") || die "DB 목록을 읽지 못함"
  for db in "${chosen[@]}"; do
    grep -qx "$db" <<<"$existing" || die "운영 DB가 없음: $db"
  done

  echo "${chosen[*]}를 $name 백업으로 바꿉니다. 그 뒤에 바뀐 내용은 사라지고, 쇼핑몰이 잠시 멈춥니다."
  if [[ -z $yes ]]; then
    # 기다리는 동안 배포와 백업이 막히므로 오래 기다리지 않는다.
    read -r -t 120 -p "계속하려면 백업 이름을 그대로 입력하세요: " answer || answer=
    [[ $answer == "$name" ]] || die "취소함. 바뀐 것은 없음"
  fi

  found=$(containers) || die "실행 중인 서비스를 확인하지 못함"
  for service in productcatalog user order frontend; do
    [[ -z $(id_of "$service" "$found") ]] || services+="${services:+ }$service"
  done
  state=restoring
  save_state || die "상태를 기록하지 못함"

  # 지금 복원할 백업을 지울 수 있으므로 여기서는 오래된 백업을 정리하지 않는다.
  save || die "지금 상태를 백업하지 못함: $reason"
  safety=$created
  log "지금 상태를 저장함: $safety"

  for db in "${chosen[@]}"; do
    log "$db 복원 중"
    load "$name" "$db" "${db}_restoring" || die "$reason"
    # 백업 뒤에 로그아웃한 세션이 되살아나지 않게 한다.
    [[ $db != user_db ]] || sql "${db}_restoring" -c "DO \$\$ BEGIN
      IF to_regclass('public.sessions') IS NOT NULL THEN TRUNCATE public.sessions; END IF; END \$\$" ||
      die "세션을 지우지 못함"
    sql "${db}_restoring" -c ANALYZE || die "$db의 통계를 만들지 못함"
    swap+=("$db:${db}_replaced" "${db}_restoring:$db")
  done

  stop_services || die "서비스를 멈추지 못함"
  rename "${swap[@]}" || die "DB를 교체하지 못함"

  # frontend는 확정한 뒤에 켠다. 되돌릴 수 있는 동안 들어온 주문이 사라지지 않게 하기 위해서다.
  for service in $services; do
    [[ $service == frontend ]] || backends+=("$service")
  done
  start_services "${backends[@]}" || die "서비스를 시작하지 못함"
  for db in "${chosen[@]}"; do
    service=${db%_db}
    [[ $service != catalog ]] || service=productcatalog
    [[ " $unhealthy " != *" $service "* ]] || gates+=("$service")
  done
  ((${#gates[@]} == 0)) || die "복원한 DB로 서비스가 정상이 되지 않음: ${gates[*]}"

  # 확정한다. 여기서 끊겨도 _replaced가 남아 있는지로 결과를 구분할 수 있다.
  for db in "${chosen[@]}"; do
    ! grep -qx "${db}_before_restore" <<<"$existing" ||
      confirm+=("${db}_before_restore:${db}_outdated")
    confirm+=("${db}_replaced:${db}_before_restore")
  done
  state=finishing
  save_state || die "상태를 기록하지 못함"
  rename "${confirm[@]}" || die "복원을 확정하지 못함"
  recover || die "마무리하지 못함"
  [[ $outcome == restored ]] || die "복원을 확정하지 못함"
  state=
  [[ -z $unhealthy ]] || die "복원했지만 정상이 아닌 서비스가 있음:$unhealthy"

  log "복원 완료: $name (${chosen[*]})"
  log "복원 전 상태로 돌아가려면: $0 restore $safety ${chosen[*]}"
  log "복원 전 DB도 남아 있습니다. 확인이 끝나면 지우세요:"
  for db in "${chosen[@]}"; do
    log "  docker exec $(docker inspect -f '{{.Name}}' "$pg" | tr -d /) dropdb -U postgres ${db}_before_restore"
  done
}

# backup-check: <백업이 없음을 처음 본 시각> <알렸으면 1>
check() {
  local latest now since=0 warned=0 at file=$root/backup-check
  flock -n 9 || return 0 # 배포, 백업, 복원 중이면 다음 주기에 확인한다.
  settle || die "$reason"
  [[ ! -f $file ]] || read -r since warned <"$file" || true
  [[ "$since $warned" =~ ^[0-9]+\ [01]$ ]] || since=0 warned=0
  now=$(date +%s) latest=$(names | tail -n 1)
  if [[ -n $latest ]]; then
    at=$(taken_at "$latest")
  else
    ((since > 0)) || since=$now
    at=$since
  fi
  if ((now - at <= 26 * 3600)); then
    warned=0
  elif ((warned == 0)) && send "백업 지연" "" "26시간 넘게 새 백업이 없음. 마지막 백업: ${latest:-없음}"; then
    warned=1 # 전송에 실패하면 다음 주기에 다시 보낸다.
  fi
  if [[ -n $latest && $warned == 0 ]]; then
    rm -f "$file"
  else
    echo "$since $warned" >"$file.new" && mv "$file.new" "$file"
  fi
}

usage() { die "사용법: backup.sh [list | verify [이름] | restore <이름> [DB...] [--yes] | check]"; }

[[ -f $root/.env ]] || die "$root가 준비되지 않음. install.sh를 먼저 실행"
mkdir -p "$backups"
exec 9>>"$root/lock"

case ${1:-} in
  "") backup ;;
  list) list ;;
  verify) (($# <= 2)) || usage; verify "${2:-}" ;;
  restore) restore "${@:2}" ;;
  check) check ;;
  *) usage ;;
esac
