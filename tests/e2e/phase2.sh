#!/usr/bin/env bash
# 2단계 회원 흐름 확인: phase2.sh <쇼핑몰 주소> <Grafana 주소>
#   개발: tests/e2e/phase2.sh http://127.0.0.1:8081 http://127.0.0.1:3001
#   운영: tests/e2e/phase2.sh http://127.0.0.1 http://127.0.0.1:3000
# 가입, 로그아웃, 로그인, 거부되는 요청과 추적·로그의 개인정보를 확인한다. 1분 안에 끝난다.
# 쇼핑몰이 이 컴퓨터의 Compose로 떠 있어야 한다. 실패로 끝나도 이번에 만든 계정만 지운다.
# 가입 제한(IP마다 1시간에 30회)에 두 번씩 세어지므로 1시간에 15번 넘게 실행하면 429로 실패한다.
# Grafana 비밀번호는 GRAFANA_PASSWORD에서 받고, 없으면 그 포트를 연 컨테이너에서 읽는다.
# 비밀번호와 세션 토큰은 화면과 명령 인자에 남기지 않고 임시 파일로만 주고받는다.
set -euo pipefail

[[ $# -eq 2 && $1 == http*://* && $2 == http*://* ]] || { echo "사용법: $0 <쇼핑몰 주소> <Grafana 주소>" >&2; exit 2; }
shop=${1%/} grafana=${2%/}
began=$(date +%s)
tmp=$(mktemp -d) # 권한 700

fail() { echo "실패: $*" >&2; exit 1; }
ok() { echo "통과: $*"; }

run=$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')
secret=$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')
email=e2e-$run@test.invalid
blocked_email=e2e-$run-blocked@test.invalid # 거부되어야 하는 가입에 쓴다.

# --- 정리
db='' pending='' cleaned=''
sql() {
  { echo 'SET log_min_error_statement = panic;'; cat; } |
    timeout 10 docker exec -i "$db" psql -X -q -t -A -v ON_ERROR_STOP=1 -U postgres -d user_db
}
# 이번에 만든 이메일과 정확히 같은 계정만 지운다. 세션도 함께 지워진다.
delete_accounts() {
  sql <<<"WITH d AS (DELETE FROM users WHERE email IN ('$email', '$blocked_email') RETURNING 1) SELECT count(*) FROM d;"
}
cleanup() {
  local status=$? deleted until=$((SECONDS + 8))
  trap - EXIT
  trap '' INT TERM
  wait
  if [[ -n $db && -z $cleaned ]]; then
    # 응답을 받지 못한 가입은 조금 뒤에 계정이 생길 수 있으므로 기다리며 지운다.
    while deleted=$(delete_accounts) && [[ $deleted == 0 && -n $pending ]] && ((SECONDS < until)); do sleep 0.5; done
    if [[ -n $deleted ]]; then
      [[ $deleted == 0 ]] || echo "정리: 이번에 만든 계정 $deleted개를 지움" >&2
    else
      echo "실패: 이번에 만든 계정을 지우지 못함. user_db에서 직접 지우세요: $email, $blocked_email" >&2
      status=1
    fi
  fi
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- 준비. 지울 DB를 찾지 못하면 계정을 만들기 전에 멈춘다.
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
found=$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter label=com.docker.compose.service=postgres)
[[ -n $found && $found != *$'\n'* ]] || fail "$project 프로젝트에서 DB 컨테이너를 찾지 못함"
[[ $(db=$found sql <<<"SELECT count(*) FROM users WHERE email IN ('$email', '$blocked_email');") == 0 ]] || fail "회원 DB를 조회하지 못함"
db=$found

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
# req <이름> <경로> [curl 인자...]
req() {
  local name=$1 path=$2
  shift 2
  curl -sS -m 8 -D "$tmp/$name.head" -o "$tmp/$name.body" -w '%{http_code}' "$@" "$shop$path" >"$tmp/$name.code" || fail "$name: $path 접속 실패"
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
no_password() { ! grep -qF -f "$tmp/secret" "$tmp/$1.body" || fail "$1: 화면에 비밀번호가 들어 있음"; }
no_cookie() { [[ -z $(header "$1" set-cookie) ]] || fail "$1: 거부한 요청에 쿠키를 줌"; }
# 쿠키 속성을 확인하고 토큰을 $tmp/<이름>.token에 남긴다.
session_cookie() {
  local cookie attributes expires left
  cookie=$(header "$1" set-cookie)
  [[ $cookie != *$'\n'* && $cookie =~ ^session=([A-Za-z0-9_-]{43})\;(.*)$ ]] || fail "$1: 세션 쿠키가 없거나 하나가 아님"
  printf '%s' "${BASH_REMATCH[1]}" >"$tmp/$1.token"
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
# all <명령...>. 이름이 check_로 시작하는 함수들을 동시에 실행하고 모두 기다린다.
all() {
  local check pids=() failed=''
  for check in "$@"; do "$check" & pids+=($!); done
  for check in "${pids[@]}"; do wait "$check" || failed=1; done
  [[ -z $failed ]] || exit 1
}

printf '%s' "$email" >"$tmp/email"
printf ' %s ' "${email^^}" >"$tmp/email-variant" # 같은 계정으로 다뤄야 한다.
printf '%s' "$blocked_email" >"$tmp/email-blocked"
printf '%s' "$secret" >"$tmp/secret"
printf '%s가 &+%%"' "$secret" >"$tmp/password"
printf '%s틀림' "$secret" >"$tmp/password-wrong"

# --- 가입 → 상단 이메일
req signup-form /signup
expect signup-form 200
pending=1
submit signup /signup email password -c "$tmp/jar" --data-urlencode next=/products/mug-white
pending=''
expect signup 303
[[ $(header signup location) == /products/mug-white ]] || fail "가입 뒤 원래 보던 화면으로 이동하지 않음"
session_cookie signup
[[ $(sql <<<"SELECT count(*) FROM users WHERE email = '$email' AND password_hash LIKE '\$argon2id\$%';") == 1 ]] || fail "$project의 회원 DB에 가입한 계정이 없거나 비밀번호가 Argon2id가 아님"
req signed-in /products -b "$tmp/jar"
expect signed-in 200
{ has signed-in ">$email</span>" && has signed-in '로그아웃'; } || fail "가입한 뒤 상단에 이메일과 로그아웃이 없음"
[[ $(header signed-in cache-control) == no-store ]] || fail "로그인한 화면이 no-store가 아님"
ok "가입: 이동, 쿠키 속성, 상단 이메일"

# --- 로그아웃 → 이전 쿠키로 접속 불가
cp "$tmp/jar" "$tmp/old-jar"
req logout /logout -X POST -b "$tmp/jar" -c "$tmp/jar"
expect logout 303
[[ $(header logout location) == /products ]] || fail "로그아웃 뒤 /products로 이동하지 않음"
[[ $(header logout set-cookie) =~ ^session=\;.*Max-Age=0 ]] || fail "로그아웃해도 쿠키를 지우지 않음"
req old-cookie /products -b "$tmp/old-jar"
expect old-cookie 200
{ has old-cookie 'href="/login' && ! has old-cookie "$email"; } || fail "로그아웃한 쿠키로 아직 로그인됨"
ok "로그아웃: 쿠키 삭제, 이전 쿠키로 접속 불가"

# --- 로그인. 돌아갈 주소에 외부 사이트를 넣어도 이동하지 않아야 한다.
submit login /login email password -b "$tmp/jar" -c "$tmp/jar" --data-urlencode next=https://evil.example/
expect login 303
[[ $(header login location) == /products ]] || fail "로그인 뒤 이동할 주소가 /products가 아님"
session_cookie login
! cmp -s "$tmp/signup.token" "$tmp/login.token" || fail "다시 로그인해도 세션 토큰이 같음"
ok "로그인: 새 세션, 외부 주소로 이동하지 않음"

# --- 거부되는 요청. 서로 영향이 없어 동시에 보낸다.
check_wrong_password() {
  submit wrong-password /login email password-wrong
  expect wrong-password 401
  { has wrong-password '이메일 또는 비밀번호가 올바르지 않습니다' && has wrong-password "value=\"$email\""; } || fail "틀린 비밀번호의 안내가 다름"
  no_password wrong-password
  no_cookie wrong-password
  ok "틀린 비밀번호: 401"
}
check_duplicate() {
  submit duplicate /signup email-variant password
  expect duplicate 409
  has duplicate '이미 가입한 이메일입니다' || fail "중복 가입 안내가 다름"
  no_password duplicate
  no_cookie duplicate
  ok "중복 가입(대문자와 공백만 다름): 409"
}
cross_origin=('Sec-Fetch-Site: cross-site' 'Origin: https://evil.example')
check_cross_origin() {
  local i name
  for i in 0 1; do
    submit "cross-signup-$i" /signup email-blocked password -H "${cross_origin[i]}"
    submit "cross-login-$i" /login email password -H "${cross_origin[i]}"
    req "cross-logout-$i" /logout -X POST -b "$tmp/jar" -H "${cross_origin[i]}"
    for name in "cross-signup-$i" "cross-login-$i" "cross-logout-$i"; do
      expect "$name" 403
      no_cookie "$name"
    done
  done
  ok "다른 출처의 가입, 로그인, 로그아웃: 403"
}
pending=1
all check_wrong_password check_duplicate check_cross_origin
pending=''
# 막은 요청이 실제로도 아무 일을 하지 않았는지 본다.
req still-signed-in /products -b "$tmp/jar"
expect still-signed-in 200
has still-signed-in ">$email</span>" || fail "거부한 요청 뒤에 로그인이 풀림"
[[ $(sql <<<"SELECT count(*) FROM users WHERE email IN ('$email', '$blocked_email');") == 1 ]] || fail "거부한 가입으로 계정이 생김"
ok "거부한 요청 뒤에도 계정과 로그인 상태가 그대로임"

# --- 추적과 로그. 이번 요청의 기록이 모두 모인 뒤에 개인정보가 없는지 본다.
{
  printf '이메일\t%s\n비밀번호\t%s\n' "e2e-$run" "$secret"
  printf '가입 토큰\t%s\n로그인 토큰\t%s\n' "$(<"$tmp/signup.token")" "$(<"$tmp/login.token")"
  [[ -z $client_ip ]] || printf '접속 IP\t%s\n' "$client_ip"
} >"$tmp/private"
# 이름, trace_id, 로그가 있어야 하는 서비스
for name in signup signed-in logout old-cookie login wrong-password duplicate still-signed-in cross-{signup,login,logout}-{0,1}; do
  trace_id=$(header "$name" x-request-id)
  [[ $trace_id =~ ^[0-9a-f]{32}$ ]] || fail "$name: 응답의 X-Request-ID가 trace_id가 아님"
  services=frontend,user
  [[ $name != cross-* ]] || services=frontend
  echo "$name $trace_id $services"
done >"$tmp/requests"

# 기록이 아직 모자라면 1, 개인정보를 찾으면 3으로 끝난다. 찾은 값은 출력하지 않는다.
cat >"$tmp/check.py" <<'PY'
import json, re, sys
from pathlib import Path

mode, tmp = sys.argv[1], Path(sys.argv[2])
requests = [line.split() for line in (tmp / "requests").read_text().splitlines()]
private = [line.split("\t") for line in (tmp / "private").read_text().splitlines()]

def leaks(where, text):
    for label, value in private:
        # 172.18.0.1이 172.18.0.10에 걸리지 않게 앞뒤를 본다.
        pattern = r"(?<![\d.])" + re.escape(value) + r"(?!\.?\d)" if label == "접속 IP" else re.escape(value)
        if re.search(pattern, text, re.I):
            print(f"{where}에 {label}이(가) 남음", file=sys.stderr)
            sys.exit(3)

def check_trace(name, raw, services):
    spans = {}
    for r in json.loads(raw)["trace"]["resourceSpans"]:
        service = next(a["value"]["stringValue"] for a in r["resource"]["attributes"] if a["key"] == "service.name")
        for scope in r["scopeSpans"]:
            for s in scope["spans"]:
                spans[s["spanId"]] = (service, s)
    assert any(not s.get("parentSpanId") for _, s in spans.values()), f"{name}: 최상위 span이 없음"
    if "user" in services:
        queries = [s for service, s in spans.values()
                   if service == "user" and any(a["key"] == "db.query.text" for a in s.get("attributes", []))]
        assert queries, f"{name}: user의 DB 조회가 없음"
        for span in queries:
            chain = ["user"]
            while span.get("parentSpanId"):
                assert span["parentSpanId"] in spans, f"{name}: 중간 span이 없음"
                service, span = spans[span["parentSpanId"]]
                if chain[-1] != service:
                    chain.append(service)
            assert chain == ["user", "frontend"], f"{name}: DB 조회의 상위가 {chain}"
    else:
        assert {service for service, _ in spans.values()} == {"frontend"}, f"{name}: 막은 요청이 다른 서비스로 감"
    leaks(f"{name}의 추적", raw)
    for _, s in spans.values():
        for a in s.get("attributes", []):
            if a["key"].startswith(("client.", "network.peer.")):
                print(f"{name}의 추적에 {a['key']}이(가) 남음", file=sys.stderr)
                sys.exit(3)

if mode == "traces":
    for name, _, services in requests:
        check_trace(name, (tmp / f"{name}.trace").read_text(), services.split(","))
else:
    streams = json.loads((tmp / "logs").read_text())["data"]["result"]
    lines = [(s["stream"]["service"], line) for s in streams for _, line in s["values"]]
    for name, trace_id, services in requests:
        logged = {service for service, line in lines if trace_id in line}
        assert logged >= set(services.split(",")), f"{name}: {services} 중 {sorted(logged)}의 로그만 있음"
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
# wait_for <traces|logs>. 수집에는 몇 초가 걸리므로 최대 40초 기다린다.
deadline=$((SECONDS + 40))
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
checked="이메일, 비밀번호, 토큰"
[[ -z $client_ip ]] || checked+=", 접속 IP"
check_traces() { wait_for traces && ok "추적: frontend → user → DB, $checked 없음"; }
check_logs() { wait_for logs && ok "로그: 같은 trace_id로 frontend와 user, $checked 없음"; }
all check_traces check_logs
[[ -n $client_ip ]] || echo "확인하지 않음: 이 컴퓨터의 주소로 접속하지 않아 접속 IP가 남는지는 알 수 없음"

# --- 정리
deleted=$(delete_accounts) || fail "계정 삭제 실패"
[[ $deleted == 1 ]] || fail "지운 계정이 1개가 아니라 $deleted개"
cleaned=1
ok "정리: 이번에 만든 계정 1개만 지움"
echo "모든 확인 통과 (${SECONDS}초)"
