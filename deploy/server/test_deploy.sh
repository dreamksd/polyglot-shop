#!/usr/bin/env bash
# deploy.sh와 install.sh 검사. 임시 HOME, 로컬 git 저장소, 가짜 docker·curl·systemctl만 쓴다.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export HOME=$work/home XDG_CONFIG_HOME=$work/home/.config CTL=$work/ctl PATH=$work/bin:$PATH
root=$HOME/polyglot-shop-deploy
images=ghcr.io/o/shop
mkdir -p "$work/bin" "$HOME" "$CTL"

# --- 가짜 명령. $CTL의 파일로 동작을 정하고 호출을 $CTL/log에 남긴다.
cat >"$work/bin/docker" <<'D'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "image ls") cat "$CTL/images" 2>/dev/null; exit 0 ;;
  "image rm") echo "rm $3" >>"$CTL/log"; exit 0 ;;
  "compose version" | "ps -q") exit 0 ;;
  "volume inspect") [[ -e $CTL/volume ]]; exit ;;
  "compose "*) ;;
  *) exit 1 ;;
esac
while (($#)); do
  case $1 in
    --project-directory) dir=$2; shift ;;
    config | pull | up | exec | port | ps) break ;;
  esac
  shift
done
version=$(<"$dir/RELEASE")
listed() { grep -qx "$version" "$CTL/$1" 2>/dev/null; }
case $1 in
  config) ! listed bad-config ;;
  pull) [[ ! -e $CTL/no-network ]] ;;
  up)
    echo "up $version ${dir##*/} $CADDY_CONFIG_HASH" >>"$CTL/log"
    [[ ! -e $CTL/crash ]] || { rm "$CTL/crash"; kill -9 "$PPID"; exit 1; }
    [[ ! -e $CTL/slow ]] || { touch "$CTL/started"; while [[ -e $CTL/slow ]]; do sleep 0.05; done; }
    ! listed unhealthy && echo "$version" >"$CTL/running"
    ;;
  ps) printf 'caddy running healthy\nproductcatalog restarting \n' ;;
  exec) cat "$CTL/site" ;;
  port) [[ $3 == 80 ]] && echo 0.0.0.0:80 || echo 127.0.0.1:8443 ;;
esac
D
cat >"$work/bin/curl" <<'D'
#!/usr/bin/env bash
{ echo "args $*"; echo "stdin $(cat)"; } >>"$CTL/curl"
[[ ! -e $CTL/no-discord ]]
D
cat >"$work/bin/systemctl" <<'D'
#!/bin/sh
echo "systemctl $*" >>"$CTL/log"
D
cat >"$work/bin/loginctl" <<'D'
#!/bin/sh
[ "$1" != show-user ] || { echo no; exit 0; }
echo "loginctl $*" >>"$CTL/log"
[ ! -e "$CTL/no-linger" ]
D
chmod +x "$work"/bin/*

for name in docker curl systemctl loginctl; do
  [[ $(command -v "$name") == "$work/bin/$name" ]] || { echo "가짜 $name이 쓰이지 않음" >&2; exit 1; }
done

fail() { echo "실패: $*" >&2; [[ ! -f $work/out ]] || sed 's/^/  | /' "$work/out" >&2; exit 1; }
equal() { [[ $2 == "$3" ]] || fail "$1: '$2' (기대값 '$3')"; }
has() { grep -qF -- "$2" "$1" || fail "$1에 '$2'가 없음"; }
current() { basename "$(readlink "$root/current")"; }
live() { basename "$(readlink "$root/live")"; }
running() { cat "$CTL/running" 2>/dev/null; }
ups() { grep -c '^up ' "$CTL/log" || true; }
# run <기대 종료 코드> [인자...]
run() {
  local want=$1 code=0
  shift
  : >"$CTL/log" && : >"$CTL/curl"
  "$root/bin/deploy.sh" "$@" >"$work/out" 2>&1 || code=$?
  equal "종료 코드" "$code" "$want"
}
# publish [caddy 설정]. deploy 브랜치에 새 버전을 올리고 version에 이름을 남긴다.
count=0
publish() {
  local digest
  count=$((count + 1))
  version=$(printf 'main%s' "$count" | sha1sum | cut -c 1-40)
  digest=$(printf '%s' "$count" | sha256sum | cut -c 1-64)
  echo "${1:-same}" >"$work/repo/deploy/caddy/Caddyfile"
  echo "$version" >"$work/repo/RELEASE"
  echo "FRONTEND_IMAGE=$images/frontend@sha256:$digest" >"$work/repo/release.env"
  echo "$images/frontend@sha256:$digest" >>"$CTL/images"
  git -C "$work/repo" add -A
  git -C "$work/repo" commit -qm "$version"
  git -C "$work/repo" push -q origin HEAD:deploy
}

git init -q --bare "$work/origin.git"
git init -q "$work/repo"
git -C "$work/repo" remote add origin "$work/origin.git"
mkdir -p "$work/repo/deploy/caddy"
cp "$here/../config-hash.sh" "$work/repo/deploy/"
touch "$work/repo/deploy/compose.yaml"
cat >"$work/repo/deploy/smoke.sh" <<'D'
#!/usr/bin/env bash
echo "smoke $*" >>"$CTL/log"
! grep -qx "$(<"$HOME/polyglot-shop-deploy/live/RELEASE")" "$CTL/bad-smoke" 2>/dev/null ||
  { echo "smoke 실패: /products 응답 503" >&2; exit 1; }
D
chmod +x "$work/repo/deploy/smoke.sh"
echo :80 >"$CTL/site"
printf '%s\n' "polyglot-shop-dev/frontend@sha256:dev" "caddy@sha256:other" "ghcr.io/o/shop-other/a@sha256:x" >"$CTL/images"

echo "== 설치"
touch "$CTL/volume"
if "$here/install.sh" "$work/origin.git" >"$work/out" 2>&1; then fail "이전 DB가 있는데 새 비밀번호를 만듦"; fi
rm "$CTL/volume"
touch "$CTL/no-linger"
"$here/install.sh" "$work/origin.git" >"$work/out" 2>&1 || fail install
has "$work/out" "sudo loginctl enable-linger"
rm "$CTL/no-linger"
equal ".env 권한" "$(stat -c %a "$root/.env")" 600
if grep -q '_PASSWORD=$' "$root/.env"; then fail "빈 비밀번호가 남음"; fi
if grep -qF "$(sed -n 's/^POSTGRES_PASSWORD=//p' "$root/.env")" "$work/out"; then fail "비밀번호가 출력됨"; fi
has "$CTL/log" "systemctl --user enable --now polyglot-shop-deploy.timer polyglot-shop-backup.timer"
for unit in {deploy,backup}.{service,timer}; do
  [[ -f $XDG_CONFIG_HOME/systemd/user/polyglot-shop-$unit ]] || fail "유닛이 없음: $unit"
done
[[ -f $XDG_CONFIG_HOME/systemd/user/polyglot-shop-loadtest.service && -f $root/loadtest/server.py && -f $root/loadtest/index.html ]] ||
  fail "부하 테스트 페이지가 설치되지 않음"
has "$CTL/log" "systemctl --user restart polyglot-shop-loadtest.service"
equal "loadtest.env 권한" "$(stat -c %a "$root/loadtest.env")" 600
grep -qE '^LOADTEST_PASSWORD=.{16,}$' "$root/loadtest.env" || fail "부하 테스트 비밀번호가 없음"
if grep -qF "$(sed -n 's/^LOADTEST_PASSWORD=//p' "$root/loadtest.env")" "$work/out"; then fail "부하 테스트 비밀번호가 출력됨"; fi
equal "백업 폴더 권한" "$(stat -c %a "$root/backups")" 700
before=$(sha256sum "$root/.env" "$root/loadtest.env")
"$here/install.sh" "$work/origin.git" >"$work/out" 2>&1 || fail "두 번째 install"
equal "다시 설치해도 .env 유지" "$(sha256sum "$root/.env" "$root/loadtest.env")" "$before"
equal "설치가 임시 파일을 남기지 않음" "$(find "$root" -maxdepth 1 -name '.*env.*' ! -name .env)" ""

echo "== 설치가 도중에 끊김"
# 새 deploy.sh가 놓였을 때는 notify.sh가 이미 있어야 한다.
mkdir "$work/partial" && cp -a "$here"/../../deploy "$here"/../../.env.example "$work/partial/"
rm "$work/partial/deploy/server/deploy.sh" "${root:?}"/bin/*
if "$work/partial/deploy/server/install.sh" "$work/origin.git" >"$work/out" 2>&1; then fail "deploy.sh 없이 설치됨"; fi
equal "deploy.sh를 마지막에 바꿈" "$(cd "$root/bin" && echo *)" "backup.sh notify.sh"
"$here/install.sh" "$work/origin.git" >"$work/out" 2>&1 || fail "다시 설치"

echo "== git을 받지 못함"
run 1
[[ ! -e $root/failed ]] || fail "failed에 기록됨"

echo "== 첫 배포 실패"
publish && echo "$version" >>"$CTL/unhealthy"
run 1
has "$work/out" "[첫 배포 실패, 되돌릴 버전 없음] polyglot-shop ${version:0:7} - 컨테이너 시작 실패: productcatalog"
has "$root/failed" "$version"
run 0
equal "실패한 버전은 다시 시도하지 않음" "$(ups)" 0

echo "== 성공 (웹훅 없음)"
publish && v1=$version
run 0
equal current "$(current)" "$v1"
equal "live로 실행" "$(grep '^up ' "$CTL/log" | cut -d ' ' -f 2-3)" "$v1 live"
equal ":80은 HTTP로 확인" "$(grep ^smoke "$CTL/log")" "smoke http://127.0.0.1:80"
equal "웹훅이 비면 보내지 않음" "$(cat "$CTL/curl")" ""
run 0
equal "같은 버전은 그대로" "$(ups)" 0

echo "== Discord와 도메인"
sed -i 's|^DISCORD_WEBHOOK_URL=.*|DISCORD_WEBHOOK_URL="https://discord.example/secret-token"|' "$root/.env"
echo "shop.example.com, www.example.com" >"$CTL/site"
publish && v2=$version
run 0
equal "도메인은 HTTPS로 확인" "$(grep ^smoke "$CTL/log")" "smoke https://shop.example.com 127.0.0.1:8443"
has "$CTL/curl" 'stdin url = "https://discord.example/secret-token"'
has "$CTL/curl" "[배포 성공] polyglot-shop ${v2:0:7}"
if grep -q '^args.*secret-token' "$CTL/curl" || grep -q secret-token "$work/out"; then fail "웹훅 주소가 드러남"; fi
grep '^args' "$CTL/curl" | sed 's/.*--json //' | python3 -c 'import json,sys; json.load(sys.stdin)' || fail "JSON이 아님"
echo http://shop.example.com >"$CTL/site"
publish && v3=$version && touch "$CTL/no-discord"
run 0
equal "http:// 도메인" "$(grep ^smoke "$CTL/log")" "smoke http://shop.example.com 127.0.0.1:80"
equal "Discord가 실패해도 배포는 성공" "$(current)" "$v3"
rm "$CTL/no-discord"

echo "== 실패와 복구"
for kind in unhealthy bad-smoke; do
  publish changed && echo "$version" >>"$CTL/$kind"
  run 1
  equal "$kind: 이전 버전 실행" "$(running) $(live) $(current)" "$v3 $v3 $v3"
  equal "$kind: 설정도 되돌림" "$(grep -c '^up ' "$CTL/log") $(grep '^up ' "$CTL/log" | cut -d ' ' -f 4 | sort -u | wc -l)" "2 2"
  has "$CTL/curl" "[배포 실패, 이전 버전 ${v3:0:7}(으)로 복구함] polyglot-shop ${version:0:7}"
  has "$root/failed" "$version"
  run 0
  equal "$kind: 다시 시도하지 않음" "$(ups)" 0
done
publish && echo "$version" >>"$CTL/bad-config"
run 1
equal "설정 오류: 실행 중인 버전 유지" "$(ups) $(live)" "0 $v3"
has "$root/failed" "$version"

echo "== 이미지와 git을 받지 못함"
publish && v4=$version && touch "$CTL/no-network"
run 1
equal "실행 중인 버전 유지" "$(ups) $(live)" "0 $v3"
if grep -q "$v4" "$root/failed"; then fail "failed에 기록됨"; fi
mv "$work/origin.git" "$work/away.git"
run 1
equal "git 실패" "$(ups) $(live)" "0 $v3"
mv "$work/away.git" "$work/origin.git" && rm "$CTL/no-network"

echo "== PAUSE와 동시 실행"
touch "$root/PAUSE"
run 0
equal PAUSE "$(ups)" 0
rm "$root/PAUSE"
touch "$CTL/slow" && : >"$CTL/log"
"$root/bin/deploy.sh" >"$work/first" 2>&1 &
until [[ -e $CTL/started ]]; do sleep 0.05; done
"$root/bin/deploy.sh" >"$work/out" 2>&1 || fail "동시 실행의 종료 코드"
has "$work/out" "다른 배포나 백업이 실행 중"
rm "$CTL/slow" && wait $!
equal "다음 주기에 다시 시도해 성공" "$(current) $(ups)" "$v4 1"

echo "== 중단된 복원이 남아 있음"
publish && touch "$root/restoring"
run 0
equal "정리할 때까지 배포하지 않음" "$(ups) $(current)" "0 $v4"
run 1 apply
run 1 rollback
equal "수동 명령도 거부" "$(ups) $(current)" "0 $v4"
rm "$root/restoring"
run 0
equal "정리한 뒤 배포" "$(current)" "$version"

echo "== 배포 도중 꺼짐"
publish && v5=$version && touch "$CTL/crash"
run 137
run 0
equal "이어서 배포" "$(current)" "$v5"
publish && echo "$version" >>"$CTL/unhealthy" && touch "$CTL/crash"
run 137
echo "$version 기록 후 꺼짐" >>"$root/failed"
run 0
equal "기록 후 꺼졌으면 복구" "$(running) $(live)" "$v5 $v5"
run 0
equal "복구는 한 번만" "$(ups)" 0

echo "== 정리"
equal "최근 3개만 남김" "$(find "$root/releases" -mindepth 1 -maxdepth 1 | wc -l)" 3
equal "쓰는 설정만 남김" "$(find "$root/configs" -mindepth 1 -maxdepth 1 | wc -l)" 1
[[ -f $root/live/deploy/caddy/Caddyfile ]] || fail "설정이 사라짐"
publish changed && v6=$version
run 0
if grep '^rm ' "$CTL/log" | grep -v "^rm $images/" >/dev/null; then fail "다른 이미지를 지움"; fi
equal "이미지는 세 개 남김" "$(($(grep -c "^$images/" "$CTL/images") - $(grep -c '^rm ' "$CTL/log")))" 3
equal "바뀐 설정" "$(cat "$root/live/deploy/caddy/Caddyfile")" changed

echo "== 수동 명령"
run 0 apply
equal "apply는 현재 버전을 다시 반영" "$(grep '^up ' "$CTL/log" | cut -d ' ' -f 2)" "$v6"
run 0 rollback
equal "직전 버전으로" "$(running) $(current)" "$v5 $v5"
run 0
equal "되돌린 버전이 다시 배포되지 않음" "$(ups)" 0
run 1 rollback ../../etc

echo "== 복구까지 실패"
echo "$v5" >>"$CTL/unhealthy"
publish && echo "$version" >>"$CTL/unhealthy"
run 1
has "$CTL/curl" "[복구 실패, 직접 확인 필요] polyglot-shop ${version:0:7}"
run 0
equal "반복하지 않음" "$(ups)" 0

echo "== 새 버전을 받지 못하는 상태가 이어짐"
delay=$root/fetch-delay
# age <초>. 처음 실패한 시각을 과거로 옮긴다.
age() { awk -v s="$1" '{ $1 -= s; print }' "$delay" >"$delay.t" && mv "$delay.t" "$delay"; }
sent() { grep -c '^args' "$CTL/curl" || true; }
failed_before=$(sha256sum "$root/failed")
publish && v7=$version && touch "$CTL/no-network"
run 1
[[ -s $delay ]] || fail "받지 못한 시각이 기록되지 않음"
age 800 && run 1
equal "15분 전에는 알리지 않음" "$(sent)" 0
rm "$CTL/no-network" && run 0
equal "15분 전에 회복하면 배포 성공만 알림" "$(sent) $(current)" "1 $v7"
has "$CTL/curl" "[배포 성공]"
[[ ! -e $delay ]] || fail "회복 후 기록이 남음"

publish && v8=$version && touch "$CTL/no-network"
run 1
age 900 && touch "$CTL/no-discord" && run 1
rm "$CTL/no-discord" && run 1
equal "전송에 실패한 알림은 다음 주기에 다시 보냄" "$(sent)" 1
has "$CTL/curl" "[배포 지연, 새 버전을 받지 못함] polyglot-shop ${v8:0:7} - 이미지 pull 실패"
age 9000 && run 1
equal "한 번만 알림" "$(sent) $(ups) $(live)" "0 0 $v7"
rm "$CTL/no-network" && run 0
equal "정상화와 배포 성공" "$(sent) $(current)" "2 $v8"
has "$CTL/curl" "[새 버전 받기 정상화] polyglot-shop ${v8:0:7}"
run 0
equal "정상화도 한 번만" "$(sent)" 0

mv "$work/origin.git" "$work/away.git"
run 1
age 900 && run 1
has "$CTL/curl" "[배포 지연, 새 버전을 받지 못함] polyglot-shop - git fetch 실패"
mv "$work/away.git" "$work/origin.git" && run 0
equal "새 버전이 없어도 정상화를 알림" "$(sent) $(ups)" "1 0"
has "$CTL/curl" "[새 버전 받기 정상화]"

publish && echo broken >"$work/repo/RELEASE"
git -C "$work/repo" commit -qam broken && git -C "$work/repo" push -q origin HEAD:deploy
run 1
age 900 && run 1
has "$CTL/curl" "polyglot-shop - RELEASE 이상"
publish && chmod 555 "$root/releases" && run 1
has "$work/out" "버전 파일 준비 실패"
equal "단계가 바뀌어도 다시 알리지 않음" "$(sent)" 0
chmod 755 "$root/releases" && run 0

echo "== PAUSE 동안은 세지 않음"
publish && touch "$CTL/no-network" && run 1
age 600 && touch "$root/PAUSE" && run 0
awk '{ $1 -= 3600; $3 -= 3600; print }' "$delay" >"$delay.t" && mv "$delay.t" "$delay" # 한 시간 멈춰 있었다.
run 0
rm "$root/PAUSE" && run 1
equal "멈춘 시간은 빼고 10분" "$(sent)" 0
age 300 && run 1
equal "멈추기 전 시간은 이어서 셈" "$(sent)" 1
rm "$CTL/no-network" && run 0
equal "failed는 그대로" "$(sha256sum "$root/failed")" "$failed_before"

echo "배포 스크립트 테스트 통과"
