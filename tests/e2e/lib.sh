#!/usr/bin/env bash
# phase2.sh와 phase3.sh가 함께 쓰는 준비, 요청, 추적·로그 확인. 직접 실행하지 않는다.
#   인자: <쇼핑몰 주소> <Grafana 주소>. 부르는 쪽의 인자를 그대로 쓴다.
#   부르는 쪽은 clean_up 함수로 이번에 만든 데이터만 지운다. 실패하거나 중단되어도 불린다.
# 쇼핑몰이 이 컴퓨터의 Compose로 떠 있어야 한다.
# Grafana 비밀번호는 GRAFANA_PASSWORD에서 받고, 없으면 그 포트를 연 컨테이너에서 읽는다.
# 비밀번호와 토큰은 화면과 명령 인자에 남기지 않고 임시 파일로만 주고받는다.
# shellcheck disable=SC2034 # 부르는 쪽에서 쓰는 변수가 있다.

[[ $# -eq 2 && $1 == http*://* && $2 == http*://* ]] || { echo "사용법: $0 <쇼핑몰 주소> <Grafana 주소>" >&2; exit 2; }
shop=${1%/} grafana=${2%/}
began=$(date +%s)
tmp=$(mktemp -d) # 권한 700

fail() { echo "실패: $*" >&2; exit 1; }
ok() { echo "통과: $*"; }

# --- 정리
clean_up() { :; }
finish() {
  local status=$?
  trap - EXIT
  trap '' INT TERM HUP
  wait
  clean_up || status=1
  rm -rf "$tmp"
  exit "$status"
}
trap finish EXIT
# 중단되면 보낸 요청이 아직 처리 중일 수 있다.
interrupted() { : >"$tmp/unanswered"; exit "$1"; }
trap 'interrupted 129' HUP
trap 'interrupted 130' INT
trap 'interrupted 143' TERM

# --- 준비
port_of() {
  local host=${1#*://}
  host=${host%%/*}
  if [[ $host =~ :([0-9]+)$ ]]; then echo "${BASH_REMATCH[1]}"; elif [[ $1 == https://* ]]; then echo 443; else echo 80; fi
}
# container_on <포트> <설명>
container_on() {
  local id
  id=$(docker ps -q --filter "publish=$1") || fail "docker를 쓸 수 없음"
  [[ -n $id && $id != *$'\n'* ]] || fail "$1 포트를 연 $2 컨테이너를 찾지 못함"
  echo "$id"
}
shop_container=$(container_on "$(port_of "$shop")" 쇼핑몰)
project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$shop_container")
[[ -n $project ]] || fail "쇼핑몰 컨테이너의 Compose 프로젝트를 알 수 없음"
# service_container <서비스>. 쇼핑몰과 같은 프로젝트에서 찾는다.
service_container() {
  local id
  id=$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter "label=com.docker.compose.service=$1")
  [[ -n $id && $id != *$'\n'* ]] || fail "$project 프로젝트에서 $1 컨테이너를 찾지 못함"
  echo "$id"
}
postgres=$(service_container postgres)
# sql <DB>. 표준 입력의 SQL을 실행한다. 실패해도 DB 로그에 SQL을 남기지 않는다.
sql() {
  { echo 'SET log_min_error_statement = panic;'; cat; } |
    timeout 10 docker exec -i "$postgres" psql -X -q -t -A -v ON_ERROR_STOP=1 -U postgres -d "$1"
}

password=${GRAFANA_PASSWORD:-}
if [[ -z $password ]]; then
  grafana_container=$(container_on "$(port_of "$grafana")" Grafana)
  password=$(docker exec "$grafana_container" printenv GF_SECURITY_ADMIN_PASSWORD) || fail "Grafana 비밀번호를 읽지 못함"
fi
password=${password//\\/\\\\} password=${password//\"/\\\"}
api() {
  local path=$1
  shift
  printf 'user = "admin:%s"\n' "$password" | curl -sSf -m 5 -K - "$@" "$grafana$path"
}
# 틀린 비밀번호로 반복하면 Grafana가 계정을 5분 동안 잠그므로 먼저 한 번만 확인한다.
api /api/user >/dev/null || fail "Grafana에 로그인하지 못함"

# 이 컴퓨터에서 접속하면 Caddy에는 도커 네트워크의 게이트웨이 주소로 보인다.
client_ip=''
if [[ $shop =~ ://(127\.0\.0\.1|localhost)(:|/|$) ]]; then
  client_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{"\n"}}{{end}}' "$shop_container" | sed '/^$/d')
  [[ $client_ip =~ ^[0-9.]+$ ]] || fail "접속 IP를 알 수 없음"
fi

# --- 요청. 이름마다 $tmp/<이름>.code, .head, .body에 결과를 남긴다.
# req <이름> <경로> [curl 인자...]. 답을 받지 못하면 unanswered 파일을 남긴다.
req() {
  local name=$1 path=$2
  shift 2
  curl -sS -m 8 -D "$tmp/$name.head" -o "$tmp/$name.body" -w '%{http_code}' "$@" "$shop$path" >"$tmp/$name.code" ||
    { : >"$tmp/unanswered"; fail "$name: $path 접속 실패"; }
}
# submit <이름> <경로> <이메일 파일> <비밀번호 파일> [curl 인자...]
submit() {
  local name=$1 path=$2 email_file=$3 password_file=$4
  shift 4
  req "$name" "$path" --data-urlencode "email@$tmp/$email_file" --data-urlencode "password@$tmp/$password_file" "$@"
}
header() { tr -d '\r' <"$tmp/$1.head" | sed -n "s/^$2: //Ip"; }
has() { grep -qF -- "$2" "$tmp/$1.body"; }
expect() {
  local code
  code=$(<"$tmp/$1.code")
  [[ $code != 429 ]] || fail "$1: 시도 제한(429)에 걸림. 1시간 뒤에 다시 실행하세요"
  [[ $code == "$2" ]] || fail "$1: 응답이 $2가 아니라 $code"
}
no_cookie() { [[ -z $(header "$1" set-cookie) ]] || fail "$1: 쿠키를 주면 안 되는 응답에 쿠키가 있음"; }
# token_cookie <이름> <쿠키 이름> <파일>. 7일짜리 토큰 쿠키의 속성을 확인하고 토큰을 $tmp/<파일>에 남긴다.
token_cookie() {
  local cookie attributes expires left
  cookie=$(header "$1" set-cookie | grep "^$2=" || true)
  [[ $cookie != *$'\n'* && $cookie =~ ^$2=([A-Za-z0-9_-]{43})\;(.*)$ ]] || fail "$1: $2 쿠키가 없거나 하나가 아님"
  printf '%s' "${BASH_REMATCH[1]}" >"$tmp/$3"
  attributes="${BASH_REMATCH[2]};"
  [[ $attributes == *' HttpOnly;'* && $attributes == *' SameSite=Lax;'* && $attributes == *' Path=/;'* ]] || fail "$1: 쿠키 속성이 다름:$attributes"
  if [[ $shop == https://* ]]; then
    [[ $attributes == *' Secure;'* ]] || fail "$1: HTTPS인데 쿠키에 Secure가 없음"
  else
    [[ $attributes != *' Secure;'* ]] || fail "$1: HTTP인데 쿠키에 Secure가 있음"
  fi
  expires=$(sed -n 's/.* Expires=\([^;]*\);.*/\1/p' <<<"$attributes")
  left=$(($(date -d "${expires:-1970-01-01}" +%s) - $(date +%s)))
  ((left > 604800 - 60 && left <= 604800 + 60)) || fail "$1: 쿠키 만료가 7일 뒤가 아님"
}
cross_origin=('Sec-Fetch-Site: cross-site' 'Origin: https://evil.example')
# all <명령...>. 이름이 check_로 시작하는 함수들을 동시에 실행하고 모두 기다린다.
all() {
  local check pids=() failed=''
  for check in "$@"; do "$check" & pids+=($!); done
  for check in "${pids[@]}"; do wait "$check" || failed=1; done
  [[ -z $failed ]] || exit 1
}

# --- 추적과 로그. 이번 요청의 기록이 모두 모인 뒤에 개인정보가 없는지 본다.
: >"$tmp/private"
: >"$tmp/requests"
# secret_value <이름> <값>. 추적과 로그에 없어야 하는 값
secret_value() { printf '%s\t%s\n' "$1" "$2" >>"$tmp/private"; }
[[ -z $client_ip ]] || secret_value "접속 IP" "$client_ip"
# traced <이름> <경로 목록>. 경로는 쉼표로 나눈다.
#   frontend>order>cart  cart의 저장소 조회가 이 순서로 불렸다. 적은 서비스의 조회는 적은 경로로만 불려야 한다.
#   frontend             frontend만 처리하고 다른 서비스를 부르지 않았다.
#   !cart                cart를 부르지 않았다.
traced() {
  local trace_id
  trace_id=$(header "$1" x-request-id)
  [[ $trace_id =~ ^[0-9a-f]{32}$ ]] || fail "$1: 응답의 X-Request-ID가 trace_id가 아님"
  echo "$1 $trace_id $2" >>"$tmp/requests"
}

# 기록이 아직 모자라면 1, 개인정보를 찾으면 3으로 끝난다. 찾은 값은 출력하지 않는다.
cat >"$tmp/check.py" <<'PY'
import json, re, sys
from pathlib import Path

mode, tmp = sys.argv[1], Path(sys.argv[2])
requests = [line.split() for line in (tmp / "requests").read_text().splitlines()]
private = [line.split("\t") for line in (tmp / "private").read_text().splitlines()]

def split(paths):
    paths = paths.split(",")
    return {p for p in paths if p[0] != "!"}, {p[1:] for p in paths if p[0] == "!"}

def leaks(where, text):
    for label, value in private:
        # 172.18.0.1이 172.18.0.10에 걸리지 않게 앞뒤를 본다.
        pattern = r"(?<![\d.])" + re.escape(value) + r"(?!\.?\d)" if label == "접속 IP" else re.escape(value)
        if re.search(pattern, text, re.I):
            print(f"{where}에 {label}이(가) 남음", file=sys.stderr)
            sys.exit(3)

def check_trace(name, raw, paths):
    spans = {}
    for r in json.loads(raw)["trace"]["resourceSpans"]:
        service = next(a["value"]["stringValue"] for a in r["resource"]["attributes"] if a["key"] == "service.name")
        for scope in r["scopeSpans"]:
            for s in scope["spans"]:
                spans[s["spanId"]] = (service, s)
    assert any(not s.get("parentSpanId") for _, s in spans.values()), f"{name}: 최상위 span이 없음"
    expected, forbidden = split(paths)
    called = {service for service, _ in spans.values()}
    if expected == {"frontend"}:
        assert called == {"frontend"}, f"{name}: 막은 요청이 다른 서비스로 감"
    else:
        assert not called & forbidden, f"{name}: 부르면 안 되는 {sorted(called & forbidden)}을(를) 부름"
        targets, found = {p.split(">")[-1] for p in expected}, set()
        for service, span in spans.values():
            keys = {a["key"]: a["value"].get("stringValue") for a in span.get("attributes", [])}
            if service not in targets or not ("db.query.text" in keys or keys.get("db.system.name") == "redis"):
                continue
            chain = [service]
            while span.get("parentSpanId"):
                assert span["parentSpanId"] in spans, f"{name}: 중간 span이 없음"
                service, span = spans[span["parentSpanId"]]
                if chain[0] != service:
                    chain.insert(0, service)
            found.add(">".join(chain))
        assert found == expected, f"{name}: 저장소 조회의 경로가 {sorted(expected)}이(가) 아니라 {sorted(found)}"
    leaks(f"{name}의 추적", raw)
    for _, s in spans.values():
        for a in s.get("attributes", []):
            if a["key"].startswith(("client.", "network.peer.")):
                print(f"{name}의 추적에 {a['key']}이(가) 남음", file=sys.stderr)
                sys.exit(3)

if mode == "traces":
    for name, _, paths in requests:
        check_trace(name, (tmp / f"{name}.trace").read_text(), paths)
else:
    streams = json.loads((tmp / "logs").read_text())["data"]["result"]
    lines = [(s["stream"]["service"], line) for s in streams for _, line in s["values"]]
    for name, trace_id, paths in requests:
        needed = {service for path in split(paths)[0] for service in path.split(">")}
        logged = {service for service, line in lines if trace_id in line}
        assert logged >= needed, f"{name}: {sorted(needed)} 중 {sorted(logged)}의 로그만 있음"
    for service, line in lines:
        leaks(f"Loki의 {service} 로그", line)
    if len(lines) >= 5000:
        print("로그가 5000줄을 넘어 모두 확인하지 못함", file=sys.stderr)
        sys.exit(3)
PY
fetch_traces() {
  local name trace_id
  {
    printf 'user = "admin:%s"\n' "$password"
    while read -r name trace_id _; do
      printf 'url = "%s/api/datasources/proxy/uid/tempo/api/v2/traces/%s"\noutput = "%s"\n' "$grafana" "$trace_id" "$tmp/$name.trace"
    done <"$tmp/requests"
  } | curl -sSf -m 5 -Z -K -
}
fetch_logs() {
  api /api/datasources/proxy/uid/loki/loki/api/v1/query_range -G --data-urlencode 'query={service=~".+"}' \
    -d "start=$((began - 1))000000000" -d "end=$(($(date +%s) + 1))000000000" -d limit=5000 >"$tmp/logs"
}
# wait_for <traces|logs>. 수집에는 몇 초가 걸리므로 두 확인을 합쳐 최대 40초 기다린다.
wait_for() {
  local status
  while true; do
    status=0
    { "fetch_$1" && python3 "$tmp/check.py" "$1" "$tmp"; } 2>"$tmp/$1.error" || status=$?
    ((status)) || return 0
    ((status != 3 && SECONDS < deadline)) || fail "$(tail -n 1 "$tmp/$1.error")"
    sleep 0.5
  done
}
# check_records <추적 설명> <로그 설명> <없어야 하는 값의 설명>
check_records() {
  local checked=$3
  [[ -z $client_ip ]] || checked+=", 접속 IP"
  deadline=$((SECONDS + 40))
  local trace_text=$1 log_text=$2
  # shellcheck disable=SC2329 # all이 부른다.
  check_traces() { wait_for traces && ok "추적: $trace_text, $checked 없음"; }
  # shellcheck disable=SC2329
  check_logs() { wait_for logs && ok "로그: $log_text, $checked 없음"; }
  all check_traces check_logs
  [[ -n $client_ip ]] || echo "확인하지 않음: 이 컴퓨터의 주소로 접속하지 않아 접속 IP가 남는지는 알 수 없음"
}
