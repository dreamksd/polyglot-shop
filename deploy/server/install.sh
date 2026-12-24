#!/usr/bin/env bash
# 자동 배포를 이 사용자 계정에 설치한다. root가 필요 없고 다시 실행해도 안전하다.
#   deploy/server/install.sh [git 주소]
# deploy.sh나 유닛 파일이 바뀌었을 때도 다시 실행한다. 기존 .env와 배포 기록은 바꾸지 않는다.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=${1:-https://github.com/dreamksd/polyglot-shop.git}
root=$HOME/polyglot-shop-deploy
units=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user

[[ $EUID -ne 0 ]] || { echo "root가 아닌 배포용 사용자로 실행하세요." >&2; exit 1; }
for command in docker git curl flock systemctl; do
  command -v "$command" >/dev/null || { echo "$command 명령이 필요합니다." >&2; exit 1; }
done
docker compose version >/dev/null || { echo "Docker Compose를 쓸 수 없습니다." >&2; exit 1; }

mkdir -p "$root"/{bin,releases,configs} "$units"
chmod 700 "$root"

if [[ ! -f $root/.env ]]; then
  if docker volume inspect polyglot-shop_postgres-data >/dev/null 2>&1; then
    echo "$root/.env가 없는데 이전 DB 볼륨(polyglot-shop_postgres-data)이 남아 있습니다." >&2
    echo "새 비밀번호로는 접속할 수 없으니 이전 .env를 되돌린 뒤 다시 실행하세요." >&2
    exit 1
  fi
  tmp=$(mktemp "$root/.env.XXXXXX") # mktemp는 권한 600으로 만든다.
  trap 'rm -f "$tmp"' EXIT
  "$here/new-env.sh" "$here/../../.env.example" >"$tmp"
  mv "$tmp" "$root/.env"
  trap - EXIT
  echo "$root/.env를 만들었습니다. Discord 알림을 받으려면 DISCORD_WEBHOOK_URL을 채우세요."
fi
chmod 600 "$root/.env"

[[ -d $root/repo.git ]] || git init -q --bare "$root/repo.git"
git -C "$root/repo.git" config remote.origin.url "$repo"

# 실행 중인 배포가 읽던 파일을 덮어쓰지 않도록 새 파일로 바꿔 끼운다.
install -m 755 "$here/deploy.sh" "$root/bin/deploy.sh.new"
mv "$root/bin/deploy.sh.new" "$root/bin/deploy.sh"
install -m 644 "$here"/polyglot-shop-deploy.{service,timer} "$units/"

systemctl --user daemon-reload
systemctl --user enable --now polyglot-shop-deploy.timer

# 로그아웃하거나 재부팅해도 사용자 타이머가 돌게 한다.
if [[ $(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null) != yes ]] &&
  ! loginctl enable-linger 2>/dev/null; then
  echo "로그아웃하면 자동 배포가 멈춥니다. 한 번만 실행하세요: sudo loginctl enable-linger $(id -un)" >&2
fi
echo "설치 완료. 기록 보기: journalctl --user -u polyglot-shop-deploy -f"
