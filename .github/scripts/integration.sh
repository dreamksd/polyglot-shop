#!/usr/bin/env bash
# 배포할 이미지로 전체 구성을 띄워 확인한다: integration.sh <release.env 파일>
# 프로젝트 이름과 포트는 COMPOSE_PROJECT_NAME, HTTP_PORT, HTTPS_PORT, GRAFANA_PORT로 바꿀 수 있다.
set -euo pipefail

release_env=$(realpath "$1")
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
export COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT_NAME:-polyglot-shop-ci}
export HTTP_PORT=${HTTP_PORT:-8080} HTTPS_PORT=${HTTPS_PORT:-8443} GRAFANA_PORT=${GRAFANA_PORT:-3000}

env_file=$(mktemp)
deploy/server/new-env.sh .env.example >"$env_file" # Discord 웹훅은 비어 있다.
files=(-f deploy/compose.yaml)
[[ ! -f observability/compose.yaml ]] || files+=(-f observability/compose.yaml)
hashes=$(deploy/config-hash.sh .)
while IFS= read -r line; do export "${line?}"; done <<<"$hashes"
compose() {
  docker compose --progress plain --project-directory . --env-file "$env_file" --env-file "$release_env" "${files[@]}" "$@"
}

cleanup() {
  status=$?
  if ((status)); then
    compose ps -a || true
    compose logs --no-color --tail 50 || true
  fi
  compose down -v --timeout 5 >/dev/null 2>&1 || true
  rm -f "$env_file"
  exit "$status"
}
trap cleanup EXIT

compose config -q
compose pull -q --policy missing
compose up -d --wait --wait-timeout 180 --pull never
deploy/smoke.sh "http://127.0.0.1:$HTTP_PORT"
for phase in 1 2 3; do
  "tests/e2e/phase$phase.sh" "http://127.0.0.1:$HTTP_PORT" "http://127.0.0.1:$GRAFANA_PORT"
done
