# shellcheck shell=bash
# deploy.sh와 backup.sh가 함께 쓰는 기록과 Discord 알림. 부르는 쪽에서 root를 정한 뒤 source로 읽는다.
: "${root:?}"

# 터미널이 끊겨 출력하지 못해도 하던 일은 이어 간다.
log() { echo "$*" || true; }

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
# 알림을 보내지 못해도 하던 일에는 영향이 없다.
notify() { send "$@" || true; }
