#!/usr/bin/env bash
# .env.example을 읽어 빈 비밀번호를 무작위 값으로 채운 내용을 표준 출력으로 낸다.
#   new-env.sh .env.example >.env   (권한 600인 파일에 써야 한다)
set -euo pipefail

while IFS= read -r line || [[ -n $line ]]; do
  if [[ $line =~ ^[A-Z_]+_PASSWORD=$ ]]; then
    line+=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
  fi
  printf '%s\n' "$line"
done <"${1:?사용법: new-env.sh <.env.example>}"
