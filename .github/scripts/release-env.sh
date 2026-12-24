#!/usr/bin/env bash
# release.env를 표준 출력으로 낸다: release-env.sh <이미지 저장소> <태그> <deploy 브랜치 참조> <새로 빌드한 서비스 JSON 배열>
# 새로 빌드한 서비스는 태그의 다이제스트를, 나머지는 deploy 브랜치의 기존 줄을 그대로 쓴다.
set -euo pipefail

images=$1 tag=$2 deploy=$3 built=$4
previous=$(git show "$deploy:release.env" 2>/dev/null) || previous=

for dockerfile in services/*/Dockerfile; do
  name=$(basename "$(dirname "$dockerfile")")
  if [[ $built == *"\"$name\""* ]]; then
    digest=$(docker buildx imagetools inspect "$images/$name:$tag" --format '{{.Manifest.Digest}}')
    line=${name^^}_IMAGE=$images/$name@$digest
  else
    line=$(grep "^${name^^}_IMAGE=" <<<"$previous") || line=
  fi
  [[ $line =~ ^[A-Z]+_IMAGE=[a-z0-9./:_-]+@sha256:[0-9a-f]{64}$ ]] ||
    { echo "$name 이미지 주소를 알 수 없음: '$line'" >&2; exit 1; }
  echo "$line"
done
