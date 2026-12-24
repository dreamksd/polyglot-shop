#!/usr/bin/env bash
# 무엇을 빌드하고 배포할지 정한다: plan-release.sh <deploy 브랜치 참조>
# 직전 커밋이 아니라 마지막으로 배포용으로 확정한 main 커밋(RELEASE)과 비교한다.
# 그래서 앞선 CI가 실패했더라도 아직 배포되지 않은 변경이 빠지지 않는다.
# 출력: services=<다시 빌드할 서비스의 JSON 배열>, needed=<새로 배포할 것이 있으면 true>
set -euo pipefail

deploy=${1:?사용법: plan-release.sh <deploy 브랜치 참조>}
changed() { ! git diff --quiet "$base" HEAD -- "$@"; }

base=$(git show "$deploy:RELEASE" 2>/dev/null) || base=
release_env=$(git show "$deploy:release.env" 2>/dev/null) || release_env=
all=false
if [[ -z $base ]] || ! git cat-file -e "$base^{commit}" 2>/dev/null || changed protos .dockerignore; then
  all=true
fi

services=()
for dockerfile in services/*/Dockerfile; do
  name=$(basename "$(dirname "$dockerfile")")
  if $all || changed "services/$name" || ! grep -q "^${name^^}_IMAGE=" <<<"$release_env"; then
    services+=("$name")
  fi
done

needed=false
if ((${#services[@]})) || changed deploy observability; then needed=true; fi

list=$(printf ',"%s"' "${services[@]}")
((${#services[@]})) || list=,
echo "services=[${list:1}]"
echo "needed=$needed"
