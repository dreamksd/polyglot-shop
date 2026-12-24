#!/usr/bin/env bash
# 서버의 자동 배포. install.sh가 ~/polyglot-shop-deploy/bin/에 설치하고 systemd 타이머가 1분마다 실행한다.
#   deploy.sh                  deploy 브랜치에 새 버전이 있으면 배포하고, 실패하면 이전 버전으로 되돌린다.
#   deploy.sh apply            .env를 고친 뒤 현재 버전에 반영한다.
#   deploy.sh rollback [커밋]  지정한 버전(기본: 직전 버전)으로 되돌린다. 지금 버전은 실패로 기록한다.
# 버전 이름은 deploy 브랜치의 RELEASE에 적힌 main 커밋이다.
set -euo pipefail
umask 022 # 컨테이너 안의 다른 사용자도 설정 파일을 읽어야 한다.

root=$HOME/polyglot-shop-deploy
keep=3
reason=

log() { echo "$*"; }
die() { echo "$*" >&2; exit 1; }

# version_of <링크>. 링크가 없으면 빈 값
version_of() { [[ ! -L $root/$1 ]] || basename "$(readlink "$root/$1")"; }

# point <링크> <버전>. 링크가 없는 순간이 생기지 않게 바꾼다.
point() {
  ln -sfn "releases/$2" "$root/$1.new" && mv -T "$root/$1.new" "$root/$1"
}

is_failed() { [[ -f $root/failed ]] && grep -q "^$1 " "$root/failed"; }
mark_failed() { is_failed "$1" || echo "$1 $(date -Is) $2" >>"$root/failed"; }

# compose <저장소 루트> <인자...>
compose() {
  local dir=$1 files=(-f "$1/deploy/compose.yaml")
  shift
  [[ ! -f $dir/observability/compose.yaml ]] || files+=(-f "$dir/observability/compose.yaml")
  (
    hashes=$("$dir/deploy/config-hash.sh" "$dir") || exit 1
    while IFS= read -r line; do [[ -z $line ]] || export "${line?}"; done <<<"$hashes"
    exec docker compose --progress plain --project-directory "$dir" \
      --env-file "$root/.env" --env-file "$dir/release.env" "${files[@]}" "$@"
  )
}

# send <제목> <버전 또는 빈 값> [이유]. 전송에 실패하면 1을 돌려준다. 웹훅이 비었으면 기록만 남긴다.
send() {
  local text="[$1] polyglot-shop${2:+ ${2:0:7}}${3:+ - $3}" url
  log "$text"
  url=$(sed -n 's/^DISCORD_WEBHOOK_URL=//p' "$root/.env" | tail -n 1 | tr -d "\"' \r")
  [[ -n $url ]] || return 0
  text=${text//[\"\\[:cntrl:]]/ } # JSON을 깨뜨리는 글자를 없앤다.
  # 웹훅 주소는 비밀이므로 명령 인자가 아니라 표준 입력으로 넘긴다.
  printf 'url = "%s"\n' "$url" |
    curl -fsS -o /dev/null -m 10 --retry 2 -K - \
      --json "{\"content\":\"${text:0:500}\",\"allowed_mentions\":{\"parse\":[]}}" 2>/dev/null ||
    { log "Discord 알림 전송 실패"; return 1; }
}
# 알림을 보내지 못해도 배포에는 영향이 없다.
notify() { send "$@" || true; }

# 새 버전을 받지 못하는 동안의 기록: <처음 실패한 시각> <알렸으면 1> <PAUSE로 멈춘 시각 또는 0>
load_delay() {
  since=0 notified=0 paused=0
  [[ ! -f $root/fetch-delay ]] || read -r since notified paused <"$root/fetch-delay" || true
  [[ "$since $notified $paused" =~ ^[0-9]+\ [01]\ [0-9]+$ ]] || since=0 notified=0 paused=0
}
save_delay() { echo "$since $notified $paused" >"$root/fetch-delay.new" && mv "$root/fetch-delay.new" "$root/fetch-delay"; }

# 멈춘 시간은 실패로 세지 않도록 멈춘 시각을 적어 두고, 다시 시작하면 그만큼 뺀다.
pause_delay() {
  local since notified paused
  load_delay
  ((since > 0 && paused == 0)) || return 0
  paused=$(date +%s)
  save_delay
}

# delayed <단계> <버전 또는 빈 값>. 15분 넘게 받지 못하면 한 번만 알리고 끝낸다. failed에는 기록하지 않는다.
delayed() {
  local since notified paused now
  now=$(date +%s)
  load_delay
  ((paused == 0)) || since=$((since + now - paused)) paused=0
  ((since > 0 && since <= now)) || since=$now
  # 네트워크가 끊겨 알림도 못 보냈다면 다음 주기에 다시 보낸다.
  if ((notified == 0 && now - since >= 900)) && send "배포 지연, 새 버전을 받지 못함" "$2" "$1"; then
    notified=1
  fi
  save_delay
  die "$1. 다음 주기에 다시 시도"
}

# received <버전>. 지연을 알렸다면 정상화도 한 번 알린다.
received() {
  local since notified paused
  [[ -e $root/fetch-delay ]] || return 0
  load_delay
  ((notified == 0)) || send "새 버전 받기 정상화" "$1" || return 0
  rm -f "$root/fetch-delay"
}

# 설정 폴더를 내용별로 configs/에 한 벌만 둔다. 설정이 그대로인 컨테이너는 여러 배포를 지나도
# 계속 떠 있으므로, 처음 연결한 버전 폴더를 지울 때 설정이 함께 사라지면 안 된다.
share_configs() {
  local dir=$1 hashes line name path stored
  hashes=$("$dir/deploy/config-hash.sh" "$dir") || return 1
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    name=${line%%_CONFIG_HASH=*} name=${name,,}
    path=$dir/observability/$name
    [[ $name != caddy ]] || path=$dir/deploy/caddy
    stored=$name-${line#*=}
    if [[ -d $root/configs/$stored ]]; then
      rm -r "$path"
    else
      mv "$path" "$root/configs/$stored"
    fi || return 1
    ln -s "../../../configs/$stored" "$path" || return 1
  done <<<"$hashes"
}

# prepare <버전>. 가져온 deploy 브랜치를 releases/<버전>에 푼다.
prepare() {
  local dir=$root/releases/$1 tmp=$root/releases/$1.tmp
  [[ ! -d $dir ]] || return 0
  rm -rf "$tmp"
  mkdir "$tmp" &&
    git -C "$root/repo.git" archive refs/heads/deploy | tar -x -C "$tmp" &&
    share_configs "$tmp" &&
    mv "$tmp" "$dir"
}

# 사용자가 접속하는 주소와 같은 방식으로 확인한다.
# 도메인이면 이 서버로 연결을 고정한 채 HTTPS와 인증서까지 확인한다.
smoke() {
  local dir=$root/live site http https
  site=$(compose "$dir" exec -T caddy printenv SITE_ADDRESS) || return 1
  site=${site%%,*} site=${site%% *}
  http=$(compose "$dir" port caddy 80) && https=$(compose "$dir" port caddy 443) || return 1
  http=$(local_address "$http") https=$(local_address "$https")
  case $site in
    :*) "$dir/deploy/smoke.sh" "http://$http" ;;
    http://*) "$dir/deploy/smoke.sh" "$site" "$http" ;;
    # 처음 발급받는 인증서를 기다릴 시간을 준다.
    *) SMOKE_TIMEOUT=90 "$dir/deploy/smoke.sh" "https://${site#https://}" "$https" ;;
  esac
}
# 모든 주소에 연 포트는 127.0.0.1로 확인한다.
local_address() { sed -E 's/^(0\.0\.0\.0|\[::\]):/127.0.0.1:/' <<<"$1"; }

# activate <버전>. 실패하면 reason에 짧은 이유를 남긴다.
activate() {
  local bad out
  echo "$1" >"$root/in-progress"
  point live "$1" || { reason="live 링크를 바꾸지 못함"; return 1; }
  if ! compose "$root/live" up -d --wait --wait-timeout 180 --remove-orphans --pull never; then
    bad=$(compose "$root/live" ps -a --format '{{.Service}} {{.State}} {{.Health}}' 2>/dev/null |
      awk '!($2 == "running" && ($3 == "healthy" || $3 == "")) { printf "%s%s", sep, $1; sep = ", " }') || true
    reason="컨테이너 시작 실패${bad:+: $bad}"
    return 1
  fi
  if ! out=$(smoke 2>&1); then
    log "$out"
    reason=$(grep '^smoke 실패' <<<"$out" | tail -n 1) || true
    reason=${reason:-smoke를 실행하지 못함}
    return 1
  fi
}

record_success() {
  point current "$1"
  touch "$root/releases/$1" # 최근에 성공한 순서를 남긴다.
  rm -f "$root/in-progress"
}

# recover <실패한 버전> <이전 버전> <이유>
recover() {
  local cause=$3
  if [[ -z $2 ]]; then
    rm -f "$root/in-progress"
    notify "첫 배포 실패, 되돌릴 버전 없음" "$1" "$cause"
  elif activate "$2"; then
    record_success "$2"
    notify "배포 실패, 이전 버전 ${2:0:7}(으)로 복구함" "$1" "$cause"
  else
    rm -f "$root/in-progress"
    notify "복구 실패, 직접 확인 필요" "$1" "$cause / 이전 버전 ${2:0:7}: $reason"
  fi
}

# 성공한 최근 버전만 남기고, 남은 버전이 쓰지 않는 설정과 이 프로젝트의 이미지를 지운다.
cleanup() {
  local current live version path kept=() count=0 prefix used ref
  current=$(version_of current) live=$(version_of live)
  while IFS= read -r version; do
    if [[ $version == "$current" || $version == "$live" ]]; then
      kept+=("$version")
    elif [[ $version != *.tmp ]] && ! is_failed "$version" && ((count < keep - 1)); then
      kept+=("$version") count=$((count + 1))
    else
      rm -rf "${root:?}/releases/$version"
    fi
  done < <(ls -1t "$root/releases")

  for path in "$root"/configs/*; do
    [[ -d $path ]] || continue
    [[ -n $(find "$root/releases" -maxdepth 3 -type l -lname "*/configs/${path##*/}" -print -quit) ]] || rm -rf "$path"
  done

  # 이미지 주소는 <저장소>/<서비스>@sha256:... 이다. 같은 저장소 아래의 이미지만 대상으로 한다.
  prefix=$(sed -n 's/^FRONTEND_IMAGE=\(.*\/\)[^/]*@sha256:.*/\1/p' "$root/live/release.env")
  [[ $prefix == */*/ ]] || return 0
  used=$(for version in "${kept[@]}"; do sed -n 's/^[A-Z_]*_IMAGE=//p' "$root/releases/$version/release.env"; done)
  while IFS= read -r ref; do
    [[ $ref == "$prefix"*@sha256:* ]] || continue
    grep -qxF -- "$ref" <<<"$used" || docker image rm "$ref" >/dev/null 2>&1 || log "이미지를 지우지 못함: $ref"
  done < <(docker image ls --digests --format '{{.Repository}}@{{.Digest}}' | sort -u)
}

pull() { compose "$root/releases/$1" pull -q --policy missing; }

deploy() {
  local target current
  [[ ! -e $root/PAUSE ]] || { log "PAUSE가 있어 배포하지 않음"; pause_delay; return 0; }

  timeout 120 git -C "$root/repo.git" fetch -q --depth 1 origin +refs/heads/deploy:refs/heads/deploy ||
    delayed "git fetch 실패" ""
  target=$(git -C "$root/repo.git" show refs/heads/deploy:RELEASE) || delayed "RELEASE 이상" ""
  [[ $target =~ ^[0-9a-f]{40}$ ]] || delayed "RELEASE 이상" ""
  current=$(version_of current)

  if [[ $target == "$current" ]] || is_failed "$target"; then
    received "$target" # 더 받을 것이 없다.
    # 교체 도중에 꺼졌다면 마지막으로 성공한 버전을 다시 실행한다.
    if [[ -e $root/in-progress ]]; then
      recover "$target" "$current" "배포가 도중에 중단됨"
      cleanup
    fi
    return 0
  fi

  log "새 버전: $target"
  prepare "$target" || delayed "버전 파일 준비 실패" "$target"
  if ! compose "$root/releases/$target" config -q; then
    mark_failed "$target" "설정 오류"
    notify "배포 실패, 실행 중인 버전 유지" "$target" "설정 오류. 서버의 .env에 빠진 값이 있는지 확인"
    return 1
  fi
  pull "$target" || delayed "이미지 pull 실패" "$target"
  received "$target"

  if activate "$target"; then
    record_success "$target"
    notify "배포 성공" "$target"
    cleanup
  else
    # 복구 중에 꺼져도 실패한 버전을 다시 시도하지 않도록 먼저 기록한다.
    mark_failed "$target" "$reason"
    recover "$target" "$current" "$reason"
    cleanup
    return 1
  fi
}

apply() {
  local current
  current=$(version_of current)
  [[ -n $current ]] || die "배포된 버전이 없음"
  pull "$current" || die "이미지를 받지 못함"
  activate "$current" || die "반영 실패: $reason"
  record_success "$current"
  log "반영 완료: $current"
}

rollback() {
  local current target=${1:-} version
  current=$(version_of current)
  while [[ -z $target ]] && IFS= read -r version; do
    [[ $version == "$current" || $version == *.tmp ]] || is_failed "$version" || target=$version
  done < <(ls -1t "$root/releases")
  [[ -n $target && $target != "$current" ]] || die "되돌릴 버전이 없음"
  [[ $target =~ ^[0-9a-f]{40}$ && -d $root/releases/$target ]] || die "남아 있지 않은 버전: $target"
  pull "$target" || die "이미지를 받지 못함. 실행 중인 버전은 그대로임"
  [[ -z $current ]] || mark_failed "$current" "수동 복구"
  if activate "$target"; then
    record_success "$target"
    notify "수동 복구 완료" "$target"
  else
    rm -f "$root/in-progress"
    notify "복구 실패, 직접 확인 필요" "$target" "$reason"
    return 1
  fi
}

[[ -f $root/.env && -d $root/repo.git ]] || die "$root가 준비되지 않음. install.sh를 먼저 실행"
mkdir -p "$root/releases" "$root/configs"
exec 9>"$root/lock"

case ${1:-} in
  "")
    flock -n 9 || { log "다른 배포가 실행 중"; exit 0; }
    deploy
    ;;
  apply | rollback)
    flock -w 900 9 || die "실행 중인 배포가 끝나지 않음"
    "$@"
    ;;
  *) die "사용법: deploy.sh [apply | rollback [커밋]]" ;;
esac
