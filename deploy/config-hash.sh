#!/usr/bin/env bash
# 설정 폴더의 내용 해시를 이름_CONFIG_HASH=값 줄로 출력한다: config-hash.sh <루트>
# Compose 라벨에 넣으면 설정이 바뀐 서비스만 다시 만들어진다. 없는 폴더는 건너뛴다.
set -euo pipefail
export LC_ALL=C

root=${1:?사용법: config-hash.sh <루트>}
for name in CADDY ALLOY PROMETHEUS LOKI TEMPO GRAFANA; do
  dir=$root/observability/${name,,}
  [[ $name != CADDY ]] || dir=$root/deploy/caddy
  [[ -d $dir ]] || continue
  hash=$(cd "$dir" && find . -type f -print0 | sort -z | xargs -0r sha256sum | sha256sum)
  echo "${name}_CONFIG_HASH=${hash:0:16}"
done
