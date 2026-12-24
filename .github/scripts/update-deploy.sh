#!/usr/bin/env bash
# deploy 브랜치를 갱신한다: update-deploy.sh <원격 이름> <main 커밋> <release.env 파일>
# 내용은 deploy/, observability/(있을 때), release.env, RELEASE뿐이다. 작업 폴더는 건드리지 않는다.
set -euo pipefail

remote=$1 commit=$(git rev-parse --verify "$2^{commit}") release_env=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_INDEX_FILE=$work/index

parent=$(git ls-remote "$remote" refs/heads/deploy | cut -f 1)
if [[ -n $parent ]]; then
  git fetch -q --no-tags "$remote" "$parent"
  released=$(git show "$parent:RELEASE")
  # 예전 실행을 다시 돌려도 더 새로운 버전을 되돌리지 않는다.
  if [[ $released != "$commit" ]] && git merge-base --is-ancestor "$commit" "$released" 2>/dev/null; then
    echo "더 새로운 버전(${released:0:7})이 이미 배포 대상입니다. 되돌리려면 main에서 git revert를 쓰세요." >&2
    exit 1
  fi
fi

add() { git update-index --add --cacheinfo "100644,$(git hash-object -w --stdin),$1"; }
git read-tree --empty
for dir in deploy observability; do
  if git cat-file -e "$commit:$dir" 2>/dev/null; then git read-tree --prefix="$dir/" "$commit:$dir"; fi
done
add release.env <"$release_env"
add RELEASE <<<"$commit"
tree=$(git write-tree)

new=$(git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  commit-tree "$tree" ${parent:+-p "$parent"} -m "deploy: ${commit:0:7}")
if [[ -n $parent && $(git rev-parse "$parent^{tree}") == "$tree" ]]; then
  echo "바뀐 내용이 없음"
  exit 0
fi
# 그 사이 다른 갱신이 있었다면 거부되어 실패한다.
git push -q "$remote" "$new:refs/heads/deploy"
echo "deploy 브랜치 갱신: ${commit:0:7}"
