#!/usr/bin/env bash
# 2단계 회원 흐름 확인: phase2.sh <쇼핑몰 주소> <Grafana 주소>
#   개발: tests/e2e/phase2.sh http://127.0.0.1:8081 http://127.0.0.1:3001
#   운영: tests/e2e/phase2.sh http://127.0.0.1 http://127.0.0.1:3000
# 가입, 로그아웃, 로그인, 거부되는 요청과 추적·로그의 개인정보를 확인한다. 1분 안에 끝난다.
# 쇼핑몰이 이 컴퓨터의 Compose로 떠 있어야 한다. 실패로 끝나도 이번에 만든 계정만 지운다.
# 가입 제한(IP마다 1시간에 30회)에 두 번씩 세어지므로 1시간에 15번 넘게 실행하면 429로 실패한다.
# 준비, 요청, 추적·로그 확인은 lib.sh에 있다.
# shellcheck disable=SC2154 # shop, tmp, project 등은 lib.sh가 정한다.
set -euo pipefail

# shellcheck source=/dev/null
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

run=$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')
secret=$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')
email=e2e-$run@test.invalid
blocked_email=e2e-$run-blocked@test.invalid # 거부되어야 하는 가입에 쓴다.

# --- 정리
ready='' pending='' cleaned=''
# 이번에 만든 이메일과 정확히 같은 계정만 지운다. 세션도 함께 지워진다.
delete_accounts() {
  sql user_db <<<"WITH d AS (DELETE FROM users WHERE email IN ('$email', '$blocked_email') RETURNING 1) SELECT count(*) FROM d;"
}
# shellcheck disable=SC2329 # lib.sh가 부른다.
clean_up() {
  local deleted until=$((SECONDS + 8))
  [[ -n $ready && -z $cleaned ]] || return 0
  # 응답을 받지 못한 가입은 조금 뒤에 계정이 생길 수 있으므로 기다리며 지운다.
  while deleted=$(delete_accounts) && [[ $deleted == 0 && -n $pending ]] && ((SECONDS < until)); do sleep 0.5; done
  if [[ -z $deleted ]]; then
    echo "실패: 이번에 만든 계정을 지우지 못함. user_db에서 직접 지우세요: $email, $blocked_email" >&2
    return 1
  fi
  [[ $deleted == 0 ]] || echo "정리: 이번에 만든 계정 $deleted개를 지움" >&2
}
# 지울 DB를 쓸 수 없으면 계정을 만들기 전에 멈춘다.
[[ $(sql user_db <<<"SELECT count(*) FROM users WHERE email IN ('$email', '$blocked_email');") == 0 ]] || fail "회원 DB를 조회하지 못함"
ready=1

no_password() { ! grep -qF -f "$tmp/secret" "$tmp/$1.body" || fail "$1: 화면에 비밀번호가 들어 있음"; }
# 회원 화면은 세션 쿠키 하나만 준다.
session_cookie() {
  token_cookie "$1" session "$1.token"
  [[ $(header "$1" set-cookie | wc -l) == 1 ]] || fail "$1: 세션 말고 다른 쿠키를 줌"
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
[[ $(sql user_db <<<"SELECT count(*) FROM users WHERE email = '$email' AND password_hash LIKE '\$argon2id\$%';") == 1 ]] || fail "$project의 회원 DB에 가입한 계정이 없거나 비밀번호가 Argon2id가 아님"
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
[[ $(sql user_db <<<"SELECT count(*) FROM users WHERE email IN ('$email', '$blocked_email');") == 1 ]] || fail "거부한 가입으로 계정이 생김"
ok "거부한 요청 뒤에도 계정과 로그인 상태가 그대로임"

# --- 추적과 로그
secret_value 이메일 "e2e-$run"
secret_value 비밀번호 "$secret"
secret_value "가입 토큰" "$(<"$tmp/signup.token")"
secret_value "로그인 토큰" "$(<"$tmp/login.token")"
for name in signup signed-in logout old-cookie login wrong-password duplicate still-signed-in; do traced "$name" 'frontend>user'; done
for name in cross-{signup,login,logout}-{0,1}; do traced "$name" frontend; done
check_records "frontend → user → DB" "같은 trace_id로 frontend와 user" "이메일, 비밀번호, 토큰"

# --- 정리
deleted=$(delete_accounts) || fail "계정 삭제 실패"
[[ $deleted == 1 ]] || fail "지운 계정이 1개가 아니라 $deleted개"
cleaned=1
ok "정리: 이번에 만든 계정 1개만 지움"
echo "모든 확인 통과 (${SECONDS}초)"
