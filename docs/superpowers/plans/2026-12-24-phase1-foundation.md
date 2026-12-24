# 1단계: 배포·모니터링 기반 구현 계획

> **에이전트용:** 팀장이 `CLAUDE.md`의 방식으로 작업을 배정한다. 맡은 작업 절과 "공통 규칙"을 모두 읽는다.

**목표:** 상품 서비스와 웹 화면만으로 테스트, 빌드, 배포, 복구, 관찰, 알림의 전체 경로를 완성한다.

**구조:** Caddy → frontend(HTTP) → productcatalog(gRPC) → PostgreSQL. GitHub Actions가 이미지를 GHCR에 올리고 `deploy` 브랜치를 갱신하면, 서버의 타이머가 가져가 배포한다.

**설계:** `docs/superpowers/specs/2026-12-24-polyglot-shop-design.md`

## 공통 규칙

- 언어 도구를 호스트에 설치하지 않는다. 테스트와 빌드는 컨테이너에서 한다.
- 빌드 컨텍스트는 항상 저장소 루트다: `docker build -f services/<이름>/Dockerfile .`
- 서비스마다 `services/<이름>/test.sh`를 둔다. 단위·통합 테스트를 모두 실행하고, 성공하면 0으로 끝나며, 만든 컨테이너와 네트워크를 지운다. CI도 이 파일을 쓴다.
- 의존성과 베이스 이미지는 지원 중인 안정 버전을 직접 확인해 고정한다. `latest`는 금지한다.
- gRPC 코드는 이미지 빌드 중 `protos/`에서 생성하고 커밋하지 않는다. Go 모듈명은 `polyglot-shop/<이름>`, 생성 위치는 `internal/genproto/catalogv1`이며, proto에 `go_package`가 없으므로 protoc의 `M` 옵션으로 지정한다.
- 런타임 이미지는 root가 아닌 사용자로 실행하고 SIGTERM을 받으면 10초 안에 정상 종료한다.
- gRPC 포트는 `50051`, frontend의 HTTP 포트는 `8080`이다.
- 빌드 인자 `GIT_SHA`를 `service.version`으로 기록한다.
- 로그는 한 줄 JSON으로 stdout에 쓴다. 필드: `time`, `level`, `msg`, `service`, 요청 처리 중이면 `trace_id`, `span_id`.
- OpenTelemetry는 표준 환경 변수(`OTEL_SERVICE_NAME`, `OTEL_EXPORTER_OTLP_ENDPOINT`, OTLP gRPC)로 설정한다. 주소가 없으면 끄고, 수집기가 멈춰도 서비스는 정상 동작해야 한다.
- 헬스체크는 실행 파일의 `healthcheck` 하위 명령으로 한다. 이미지에 curl 등을 넣지 않는다.
- 비밀 값, 개인정보, 웹훅 URL은 코드, 로그, 명령 인자, 작업 메모에 남기지 않는다.

## 설정 파일 변경 반영 규칙 (T4 확인 결과로 추가)

- 운영은 `~/polyglot-shop-deploy/live` 링크를 `--project-directory`로 쓴다. 경로가 고정되어 배포마다 PostgreSQL이 재시작되지 않는다. `live`는 `up` 직전에 새 버전으로 바꾸고, 성공하면 `current`에 기록한다. 실패하면 `live`를 이전 버전으로 되돌린다.
- 설정 파일을 연결한 서비스에는 라벨 `config-hash: ${<이름>_CONFIG_HASH:-dev}`를 붙인다. 이름은 `CADDY`, `ALLOY`, `PROMETHEUS`, `LOKI`, `TEMPO`, `GRAFANA`. 내용이 바뀐 서비스만 다시 만들어지고, 복구할 때도 같은 방식으로 되돌아간다.
- 해시는 T5의 `deploy/config-hash.sh <루트>`가 `이름_CONFIG_HASH=값` 줄로 출력한다. 대상은 `deploy/caddy/`와 `observability/<소문자 이름>/`이며 없는 폴더는 건너뛴다. `deploy.sh`와 `dev.sh`가 함께 쓴다.

## 놓치기 쉬운 상황

각 항목은 괄호 안의 작업에서 테스트로 고정한다.

1. 검색어에 `%`, `_`, 따옴표, HTML이 들어와도 글자 그대로 검색하고 안전하게 표시한다. (T2, T3)
2. DB가 늦게 뜨거나 실행 중 끊겼다 돌아와도 서비스가 스스로 회복한다. (T2)
3. 네트워크 문제로 이미지를 못 받은 버전은 "실패한 버전"으로 기록하지 않고 다음 주기에 다시 시도한다. (T5)
4. 앞선 CI가 실패한 뒤의 커밋에서도 아직 배포되지 않은 서비스 변경이 빠지지 않는다. (T5)
5. Discord 웹훅이 비어 있어도 전체가 실행되고 배포된다. (T5, T6)

---

### T2: productcatalog 서비스 (productcatalog)

**파일:** `services/productcatalog/` (`cmd/`, `internal/`, `migrations/`, `Dockerfile`, `test.sh`)

**사용:** `protos/shop/catalog/v1/catalog.proto`
**제공:** `productcatalog:50051`의 `ProductCatalogService`와 `grpc.health.v1.Health`. 환경 변수 `DATABASE_URL`(필수), `PORT`(기본 50051).

- [ ] 실제 PostgreSQL을 쓰는 실패 테스트를 먼저 작성한다.
  - 기본 조회: 12개, `total=12`, id 오름차순. `limit=5, offset=10`이면 2개, `total=12`
  - `query="머그"`는 `mug-white`만, `query="%"`와 `query="_"`는 0개
  - `limit=101`, `limit=-1`, `offset=-1`, 101자 검색어(글자 수 기준), 101개 id는 `INVALID_ARGUMENT`
  - 없는 상품은 `NOT_FOUND`. `BatchGetProducts(["mug-white","none"])`은 1개
  - DB가 끊기면 health가 `NOT_SERVING`, 돌아오면 재시작 없이 `SERVING`. 끊긴 동안 조회는 `UNAVAILABLE`이고 내부 오류 문구를 노출하지 않는다.
  - 마이그레이션을 두 번 실행해도 결과가 같다.
- [ ] 마이그레이션을 실행 파일에 포함하고 시작할 때 적용한다. DB 접속은 최대 30초 재시도한다.
- [ ] 서비스, health, 추적·지표(gRPC 서버와 DB 쿼리), JSON 로그를 구현한다.
- [ ] `services/productcatalog/test.sh`가 통과하고 런타임 이미지가 뜨는지 확인한다.

**초기 상품** (`image_path`는 `/static/products/<id>.svg`, 설명은 한국어 한두 문장)

| id | 이름 | 분류 | 가격 |
|---|---|---|---|
| mug-white | 화이트 머그컵 | 주방 | 12000 |
| glass-tumbler | 유리 텀블러 | 주방 | 18000 |
| wood-tray | 원목 트레이 | 주방 | 26000 |
| linen-apron | 린넨 앞치마 | 주방 | 32000 |
| desk-lamp | 데스크 램프 | 인테리어 | 49000 |
| ceramic-vase | 세라믹 화병 | 인테리어 | 28000 |
| wall-clock | 벽시계 | 인테리어 | 35000 |
| soy-candle | 소이 캔들 | 인테리어 | 22000 |
| canvas-bag | 캔버스 가방 | 패션 | 29000 |
| knit-scarf | 니트 목도리 | 패션 | 39000 |
| paper-notebook | 무지 노트 | 문구 | 6000 |
| brass-pen | 황동 볼펜 | 문구 | 24000 |

---

### T3: 상품 목록·상세 화면 (frontend)

**파일:** `services/frontend/` (`cmd/`, `internal/`, `templates/`, `static/`, `Dockerfile`, `test.sh`)

**사용:** T2의 proto. 테스트에서는 가짜 gRPC 서버를 쓴다.
**제공:** `frontend:8080`. 환경 변수 `CATALOG_ADDR`(필수), `PORT`(기본 8080).

| 경로 | 동작 |
|---|---|
| `GET /` | `/products`로 302 이동 |
| `GET /products?q=&page=` | 한 쪽에 12개. 상품 요소마다 `data-product-id` 속성 |
| `GET /products/{id}` | 상세. 없으면 404 화면 |
| `GET /static/...` | 정적 파일. 초기 상품 12개의 SVG를 직접 제작 |
| `GET /healthz` | 프로세스가 살아 있으면 200. 다른 서비스 상태는 보지 않음 |

- [ ] 실패 테스트를 먼저 작성한다.
  - 목록에 이름과 `12,000원` 표시. 검색어 `<script>`는 이스케이프되어 표시
  - 검색 결과가 없으면 안내 문구. `page=0`, `page=abc`, 범위를 넘는 쪽은 오류 없이 처리
  - 101자 이상 검색어는 catalog를 부르지 않고 400 안내 화면
  - catalog 중단, 또는 응답이 2초를 넘으면 503 안내 화면과 요청 ID. `/healthz`는 계속 200
  - 모든 응답에 `X-Request-ID`(추적이 켜져 있으면 trace_id)와 `Content-Security-Policy: default-src 'self'`, `X-Content-Type-Options: nosniff`
- [ ] 구현한다. HTTP 서버와 gRPC 클라이언트를 계측하고 trace가 catalog로 이어지게 한다. 경로 지표에는 `/products/{id}` 같은 틀을 써서 값이 무한히 늘지 않게 한다.
- [ ] 화면은 한국어, 모바일 대응, 단순한 구성. 외부 글꼴과 스크립트는 쓰지 않는다. `frontend-design` 스킬을 참고한다.
- [ ] `services/frontend/test.sh`가 통과하고 런타임 이미지가 뜨는지 확인한다.

---

### T4: Compose·DB·Caddy (devops)

**파일:** `deploy/compose.yaml`, `deploy/compose.dev.yaml`, `deploy/caddy/Caddyfile`, `deploy/postgres/init.sh`, `deploy/dev.sh`, `deploy/smoke.sh`, `.env.example`, `.dockerignore`

**제공**
- 모든 Compose 명령은 `--project-directory <저장소 루트>`로 실행하고, 파일 안의 경로는 루트 기준이다.
- 이미지 변수: `FRONTEND_IMAGE`, `PRODUCTCATALOG_IMAGE`(다이제스트 포함 전체 주소)
- 네트워크 `edge`(caddy, frontend), `app`(서비스, DB). 모니터링은 T6이 `app`에 연결한다.
- `deploy/smoke.sh <기본 URL>`: `/healthz` 200, `/products`에 `data-product-id` 존재를 30초 안에 확인
- 운영: 프로젝트명 `polyglot-shop`, 포트 80/443. 개발: `polyglot-shop-dev`, 포트 8081. 볼륨이 섞이지 않아야 한다.

- [ ] `.env.example`에 `HTTP_BIND=127.0.0.1`, `HTTP_PORT`, `HTTPS_PORT`, `SITE_ADDRESS=:80`, DB 비밀번호, `GRAFANA_ADMIN_PASSWORD`, `DISCORD_WEBHOOK_URL`을 설명과 함께 둔다. 필수 비밀번호가 비면 Compose가 이유를 밝히고 멈춘다.
- [ ] PostgreSQL 초기화: `catalog`, `user`, `order`용 DB와 계정을 나누고 서로 접속할 수 없게 한다. 모니터링용 `pg_monitor` 계정을 만든다. 비밀번호의 특수문자로 SQL이 깨지지 않아야 한다.
- [ ] 모든 컨테이너에 설계 9절의 메모리 상한, 헬스체크, `restart: unless-stopped`, 로그 크기 제한(10MB × 3)을 둔다.
- [ ] `deploy/dev.sh up|down`: `.env`가 없으면 무작위 비밀번호로 만들고(권한 600), 이미지를 하나씩 빌드해 전체를 실행한다. `down`은 볼륨을 지우지 않는다.
- [ ] 확인: `dev.sh up` 후 smoke 통과, 재시작 후 데이터 유지, catalog 계정으로 다른 DB 접속 실패, 외부에 열린 포트가 Caddy뿐임.

---

### T5: CI·자동 배포·복구 (devops)

**파일:** `.github/workflows/pr.yml`, `.github/workflows/release.yml`, `.github/scripts/`, `deploy/server/{deploy.sh,install.sh,polyglot-shop-deploy.service,polyglot-shop-deploy.timer}`, `deploy/server/test_deploy.sh`, `docs/operations.md`

**사용:** 서비스의 `test.sh`, T4의 Compose와 `smoke.sh`, T6의 `observability/compose.yaml`(있을 때만 포함)

**CI**
- [ ] `pr.yml`: 비밀 정보 검사(gitleaks), 서비스 테스트, 배포 스크립트 테스트. 권한은 `contents: read`만 준다. `pull_request_target`은 쓰지 않는다.
- [ ] `release.yml`(`main` 푸시): 같은 검사 → 바뀐 서비스 빌드·업로드 → 새 이미지로 Compose 실행 후 smoke → `deploy` 브랜치 갱신. 동시에 하나만 실행하고 진행 중인 실행은 취소하지 않는다.
- [ ] 변경 비교 기준은 직전 커밋이 아니라 `deploy` 브랜치의 `RELEASE`에 적힌 커밋이다. 없거나 `protos/`가 바뀌면 전부 빌드한다.
- [ ] `deploy` 브랜치 내용: `deploy/`, `observability/`, `release.env`, `RELEASE`(main 커밋). 바뀌지 않은 서비스는 기존 다이제스트를 유지한다.
- [ ] 외부 Action은 커밋 해시로 고정한다.

**서버 배포** (`~/polyglot-shop-deploy/`: `.env`, `releases/<커밋>/`, `current` 링크, `failed`, `PAUSE`)
- [ ] 가짜 `docker`와 로컬 git 저장소로 다음을 검사하는 `test_deploy.sh`를 먼저 작성한다.
  - 새 버전 성공 → `current` 변경, 같은 버전 재실행 → 아무 일도 하지 않음
  - 헬스체크 또는 smoke 실패 → 이전 버전 실행, `failed` 기록, 다음 주기에 재시도하지 않음
  - git 또는 이미지 받기 실패 → 실행 중인 버전 유지, `failed`에 기록하지 않음
  - 이전 버전이 없는 첫 배포 실패, 복구까지 실패 → 각각 구분되는 알림
  - `PAUSE`가 있거나 다른 배포가 실행 중이면 종료. 웹훅이 비어 있어도 배포는 정상
- [ ] `deploy.sh`를 구현한다. 순서: 잠금 → fetch → 이미지 pull → `up -d --wait` → smoke → 기록. 최근 3개 버전만 남기고 오래된 이미지를 지운다.
- [ ] Discord에는 배포 성공, 실패·복구, 복구 실패를 보낸다. 웹훅 URL은 표준 입력으로 curl에 넘긴다.
- [ ] systemd **사용자** 타이머로 1분마다 실행한다. `install.sh`는 root 없이 동작하고 다시 실행해도 안전하다.
- [ ] `docs/operations.md`: 설치, 일시 정지, 수동 복구, Grafana 접속, 비밀 값 교체 방법.

GitHub 저장소 생성, 푸시, 이 컴퓨터에 `install.sh` 실행은 팀장이 한다.

---

### T6: 모니터링·Discord 알림 (observability)

**파일:** `observability/compose.yaml`, `observability/{alloy,prometheus,loki,tempo,grafana}/`, `observability/test.sh`

**사용:** T4의 `app` 네트워크와 `.env`. **제공:** `alloy:4317`(OTLP gRPC). 서비스용 `OTEL_*` 값은 이 Compose 파일에서 덧붙인다.

- [ ] Alloy: OTLP 수신, 컨테이너 JSON 로그 수집(이 Compose 프로젝트만), 서버·컨테이너·PostgreSQL 지표, frontend `/healthz`와 catalog gRPC health 점검. Docker 29에서 컨테이너 지표에 이름이 붙는지 실제로 확인한다.
- [ ] 보관 기간: 지표 15일, 로그 7일, 추적 3일. 메모리 상한은 설계 9절. Loki 라벨은 `service`, `level`만 쓰고 `trace_id`는 라벨로 만들지 않는다.
- [ ] Grafana는 `127.0.0.1:${GRAFANA_PORT:-3000}`에만 연다. 익명 접속과 가입을 끈다. 데이터 소스, 대시보드 4개(전체 현황, 서비스 상세, 서버·컨테이너, PostgreSQL), 알림을 파일로 관리한다. 로그 ↔ 추적 이동을 연결한다.
- [ ] 설계 8절의 알림 기준을 적용한다. 배포와 백업 알림은 스크립트가 보내므로 제외한다. 메시지는 한국어로 하고 해소 알림도 보낸다.
- [ ] 웹훅이 비어 있어도 Grafana가 정상 실행된다. 테스트는 실제 Discord 대신 가짜 수신 서버로 한다.
- [ ] `test.sh`: 상품 조회 후 같은 trace에 frontend와 productcatalog span이 있고, 그 `trace_id`로 Loki 로그가 나오며, catalog를 멈추면 알림이 가짜 서버에 도착하는지 확인한다.
- [ ] 전체 실행 상태의 실제 메모리를 측정해 보고한다.

---

### T7: 1단계 검증 (qa)

**파일:** `tests/e2e/`, `docs/verification/phase1.md`

- [ ] 설계 11절의 1, 3, 4, 5, 6번을 1단계 범위(상품 조회)에서 실제로 실행하고 명령, 결과, 걸린 시간을 기록한다.
- [ ] 고장 낸 버전의 배포와 자동 복구를 확인한다. `main`을 망가뜨리지 않도록 시험 방법은 팀장과 정한다.
- [ ] 확인하지 못한 항목은 통과로 적지 않는다.
