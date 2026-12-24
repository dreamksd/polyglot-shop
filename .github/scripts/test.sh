#!/usr/bin/env bash
# CI 스크립트 검사. 로컬 git 저장소와 가짜 docker만 쓴다.
set -euo pipefail

scripts=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

fail() { echo "실패: $*" >&2; exit 1; }
equal() { [[ $2 == "$3" ]] || fail "$1: '$2' (기대값 '$3')"; }
commit() { git add -A && git commit -qm "$1" && git push -q origin main; }
plan() { git fetch -q origin && "$scripts/plan-release.sh" origin/deploy | paste -sd ' '; }
release() { "$scripts/update-deploy.sh" origin HEAD "$work/release.env" >/dev/null; }

mkdir "$work/bin"
cat >"$work/bin/docker" <<'D'
#!/bin/sh
[ "$1 $2 $3" = "buildx imagetools inspect" ] || exit 1
[ "$4" != ghcr.io/o/shop/productcatalog:broken ] || exit 1
printf 'sha256:%s\n' "$(printf %s "$4" | sha256sum | cut -d ' ' -f 1)"
D
chmod +x "$work/bin/docker"
export PATH=$work/bin:$PATH

git init -q --bare -b main "$work/origin.git"
git init -q -b main "$work/repo"
cd "$work/repo"
git remote add origin "$work/origin.git"
mkdir -p protos deploy services/{frontend,productcatalog} docs
touch protos/a.proto docs/a services/{frontend,productcatalog}/{Dockerfile,main.go}
printf '#!/bin/sh\n' >deploy/deploy.sh && chmod +x deploy/deploy.sh
commit first

echo "== 변경 감지"
all='services=["frontend","productcatalog"] needed=true'
equal "deploy 브랜치가 없으면 전부" "$(plan)" "$all"
"$scripts/release-env.sh" ghcr.io/o/shop v1 origin/deploy '["frontend","productcatalog"]' >"$work/release.env"
release
equal "바뀐 것이 없음" "$(plan)" 'services=[] needed=false'
echo x >docs/a && commit docs
equal "문서만 바뀜" "$(plan)" 'services=[] needed=false'
echo x >deploy/compose.yaml && commit compose
equal "배포 설정만 바뀜" "$(plan)" 'services=[] needed=true'
echo x >services/frontend/main.go && commit frontend # 이 커밋의 CI가 실패했다고 본다.
echo y >docs/a && commit docs2
equal "앞선 실패의 변경이 남아 있음" "$(plan)" 'services=["frontend"] needed=true'
mkdir services/cart && touch services/cart/Dockerfile && commit cart
equal "새 서비스" "$(plan)" 'services=["cart","frontend"] needed=true'
git rm -rq services/cart && commit "remove cart"

echo "== release.env"
"$scripts/release-env.sh" ghcr.io/o/shop v2 origin/deploy '["frontend"]' >"$work/next.env"
equal "바뀌지 않은 서비스는 기존 다이제스트" \
  "$(grep PRODUCTCATALOG "$work/next.env")" "$(grep PRODUCTCATALOG "$work/release.env")"
[[ $(grep FRONTEND "$work/next.env") != "$(grep FRONTEND "$work/release.env")" ]] || fail "새 다이제스트가 아님"
if "$scripts/release-env.sh" ghcr.io/o/shop broken origin/deploy '["productcatalog"]' >/dev/null 2>&1; then
  fail "다이제스트 조회 실패를 넘어감"
fi

echo "== deploy 브랜치 갱신"
mv "$work/next.env" "$work/release.env"
mkdir -p observability && touch observability/compose.yaml && commit observability
release
git fetch -q origin
equal "브랜치 내용" "$(git ls-tree --name-only origin/deploy | paste -sd ' ')" "RELEASE deploy observability release.env"
equal "RELEASE" "$(git show origin/deploy:RELEASE)" "$(git rev-parse HEAD)"
equal "실행 권한" "$(git ls-tree origin/deploy deploy/deploy.sh | cut -c 1-6)" 100755
equal "이력이 이어짐" "$(git rev-list --count origin/deploy)" 2
equal "작업 폴더는 그대로" "$(git status --porcelain)" ""
release && git fetch -q origin
equal "다시 실행해도 그대로" "$(git rev-list --count origin/deploy)" 2
if "$scripts/update-deploy.sh" origin HEAD~1 "$work/release.env" 2>/dev/null; then fail "예전 버전으로 되돌림"; fi

echo x >protos/a.proto && commit proto
equal "protos가 바뀌면 전부" "$(plan)" "$all"
git commit -q --amend -m rewritten && release && git commit -q --amend -m again && git push -qf origin main
git reflog expire --expire=now --all && git gc -q --prune=now
equal "비교할 커밋이 사라지면 전부" "$(plan)" "$all"

echo "CI 스크립트 테스트 통과"
