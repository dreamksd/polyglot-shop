#!/usr/bin/env bash
# 빈 볼륨으로 처음 시작할 때 한 번만 실행된다. 이미 만든 DB에는 적용되지 않는다.
# 서비스마다 DB와 계정을 나누고 다른 서비스의 DB에는 접속하지 못하게 한다.
set -euo pipefail

: "${CATALOG_DB_PASSWORD:?}" "${USER_DB_PASSWORD:?}" "${ORDER_DB_PASSWORD:?}" "${MONITOR_DB_PASSWORD:?}"

# 비밀번호는 명령 인자가 아니라 환경 변수에서 읽고, psql이 :'이름'을 안전하게 따옴표로 감싼다.
# user와 order는 SQL 예약어라 계정 이름에 항상 큰따옴표가 필요하다.
psql -X -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d postgres <<'SQL'
\getenv catalog_password CATALOG_DB_PASSWORD
\getenv user_password USER_DB_PASSWORD
\getenv order_password ORDER_DB_PASSWORD
\getenv monitor_password MONITOR_DB_PASSWORD

-- 실패한 문장이 비밀번호와 함께 서버 로그에 남지 않게 한다.
SET log_min_error_statement = panic;

CREATE ROLE "catalog" LOGIN PASSWORD :'catalog_password';
CREATE ROLE "user" LOGIN PASSWORD :'user_password';
CREATE ROLE "order" LOGIN PASSWORD :'order_password';

CREATE DATABASE catalog_db OWNER "catalog";
CREATE DATABASE user_db OWNER "user";
CREATE DATABASE order_db OWNER "order";

-- 기본값은 모든 계정이 모든 DB에 접속할 수 있다. 소유자의 권한은 그대로 남는다.
REVOKE CONNECT, TEMPORARY ON DATABASE catalog_db, user_db, order_db, postgres, template1 FROM PUBLIC;

-- 모니터링 계정은 통계만 읽고 테이블 내용은 읽지 못한다.
-- 헬스체크가 이 계정으로 초기화 완료를 판단하므로 마지막에 한꺼번에 만든다.
BEGIN;
CREATE ROLE monitor LOGIN PASSWORD :'monitor_password' IN ROLE pg_monitor;
GRANT CONNECT ON DATABASE catalog_db, user_db, order_db, postgres TO monitor;
COMMIT;
SQL
