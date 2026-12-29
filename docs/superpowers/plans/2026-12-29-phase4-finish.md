# 4단계: 마무리·검증 구현 계획

> **에이전트용:** 팀장이 `CLAUDE.md`의 방식으로 작업을 배정한다. 맡은 작업 절과 아래 "공통 규칙", "놓치기 쉬운 상황"을 모두 읽는다.

**목표:** 추천과 가상 트래픽을 더하고, DB를 매일 백업해 실제로 복원해 보고, 부하와 장애 속에서 전체가 버티는지 확인한다.

**구조:** recommendation(Python)은 상태 없이 productcatalog만 조회한다. loadgenerator(Locust)는 Compose 프로필로만 실행한다. 백업은 배포와 같은 방식으로 서버의 사용자 systemd 타이머가 실행한다.

**설계:** `docs/superpowers/specs/2026-12-24-polyglot-shop-design.md` (6절, 7절 백업, 8절, 11절, 13절)
**계약:** `protos/shop/recommendation/v1/recommendation.proto`

## 공통 규칙

- 1~3단계 계획의 "공통 규칙"을 그대로 따른다.
- 서버의 `.env`에 새 필수 값을 추가하지 않는다. 추가하면 자동 배포가 멈춘다.
- 에이전트는 운영(`polyglot-shop` 프로젝트, `~/polyglot-shop-deploy/`)을 건드리지 않는다. 실제 `systemctl`도 부르지 않는다. 시험은 별도 프로젝트 이름과 임시 `HOME`에서 한다. 운영 반영과 확인은 팀장이 한다.
- 만들지 않은 컨테이너, 볼륨, 이미지, 파일은 지우지 않는다. `docker prune`은 쓰지 않는다.
- 이메일이 `@test.invalid`인 계정만 자동으로 지운다. 가상 트래픽의 계정은 `load-<실행 ID>-<번호>@test.invalid`다.

## 놓치기 쉬운 상황

1. recommendation이 멈추거나 매달려도 상품 상세와 장바구니는 정상 속도로 열리고 추천 영역만 없다. (T15)
2. 백업이 도중에 실패하거나 잘린 파일이 정상 백업으로 남지 않고, 실패했을 때 기존 백업을 지우지 않는다. (T17)
3. 복원이 도중에 실패해도 원래 DB는 그대로다. (T17)
4. 백업 타이머가 조용히 멈춰도 알게 된다. (T17)
5. 가상 트래픽을 강제로 끝내도 남은 계정과 주문을 나중에 지울 수 있고, 실제 회원의 데이터는 지워지지 않는다. (T23)

---

### T14: 추천 서비스 (recommendation)

**파일:** `services/recommendation/` (소스, 테스트, `Dockerfile`, 필요하면 `Dockerfile.dockerignore`, `test.sh`)

**사용:** `recommendation.proto`, `catalog.proto`의 `ListProducts`
**제공:** `recommendation:50051`의 `RecommendationService`와 `grpc.health.v1.Health`(자기 상태만 반영). 환경 변수 `CATALOG_ADDR`(필수), `PORT`(기본 50051). Compose 헬스체크 명령은 Dockerfile 주석에 적는다.

**정해진 값**
- 지원 중인 최신 안정 Python. 메모리 상한 128MB, 읽기 전용 파일 시스템
- 요청마다 상품 전체를 조회한다(100개씩, 최대 5쪽). 가격이 어긋나지 않게 캐시하지 않는다.
- 순서: 요청한 상품과 분류가 같은 상품, 그다음 나머지. 각 묶음 안에서는 무작위로 섞는다. 테스트에서는 난수를 고정할 수 있게 한다.
- catalog 호출 전체 제한 400ms. 호출한 쪽의 남은 시간이 더 짧으면 그것을 따른다.

- [ ] 가짜 catalog로 실패 테스트를 먼저 작성한다: 요청한 상품이 빠짐, 같은 분류가 먼저, 개수 0·4·12, 상품이 모자라면 있는 만큼, 전부 담았으면 빈 목록, 모르는 ID 무시, 100개가 넘는 상품도 모두 후보. ID 101개·빈 ID·101바이트 ID·개수 -1·13은 `INVALID_ARGUMENT`. catalog가 멈추거나 매달리면 1초 안에 `UNAVAILABLE`이고 내부 주소를 노출하지 않으며, 돌아오면 재시작 없이 회복
- [ ] 구현한다. gRPC 서버와 클라이언트를 계측해 추적이 frontend → recommendation → productcatalog로 이어지게 하고, 지표 이름은 다른 서비스와 같은 `rpc.server.call.duration`으로 맞춘다. 알림과 대시보드가 이 이름을 쓴다.
- [ ] `services/recommendation/test.sh`가 통과한다. 런타임 이미지를 `--memory 128m --read-only`로 띄워 동시 요청에도 죽지 않고 SIGTERM에 10초 안에 종료하는 것까지 확인한다.

---

### T15: 추천 영역 (frontend)

**파일:** `services/frontend/`

**사용:** `recommendation.proto`. 테스트에는 가짜 서버를 쓴다.
**제공:** 새 필수 환경 변수 `RECOMMENDATION_ADDR`

- 상품 상세와 장바구니(빈 장바구니 포함) 아래에 "함께 보면 좋은 상품" 최대 4개. 기존 상품 카드 모양을 쓴다.
- 제한 시간 500ms, 재시도 없음. 상세 화면에서는 상품 조회와 동시에 부른다. 실패하거나 비어 있으면 제목까지 숨기고, 실패는 WARN 로그로 남긴다. 화면의 상태 코드는 바뀌지 않는다.
- 주문 확인 화면과 오류 화면에는 넣지 않는다.

- [ ] 실패 테스트를 먼저 작성한다: 상세와 장바구니에 표시되고 요청에 보고 있는 상품과 담은 상품이 들어감, 오류·매달림·빈 목록이면 영역이 없고 200이며 1초 안에 응답, 없는 상품은 404 그대로, 상품명의 HTML은 이스케이프됨, `/checkout`에서는 부르지 않음
- [ ] 구현하고 `services/frontend/test.sh`를 통과시킨다. 상세와 장바구니를 데스크톱과 모바일(375px)로 캡처해 확인한다.

---

### T16: 가상 트래픽 (loadgenerator)

**파일:** `services/loadgenerator/` (소스, 테스트, `Dockerfile`, `test.sh`)

**제공:** 정해진 시간 동안 쇼핑하고 끝나는 이미지. 화면 없이(headless) 실행한다.

| 환경 변수 | 기본값 | 내용 |
|---|---|---|
| `TARGET_URL` | `http://frontend:8080` | 대상 |
| `LOAD_USERS` | 10 (1~100) | 동시 사용자 |
| `LOAD_MEMBERS` | 3 (0~10, `LOAD_USERS` 이하) | 그중 가입해 주문하는 사용자. 가입 제한이 IP마다 1시간 30회라 적게 둔다. |
| `LOAD_DURATION_SECONDS` | 300 (10~3600) | 실행 시간 |
| `LOAD_RUN_ID` | 무작위 8자 | 계정 이메일에 들어간다. `[a-z0-9]{1,16}` |

- 비회원: 목록, 검색, 상세, 담기, 수량 변경. 회원: 시작할 때 한 번 가입하고 담기, 주문, 내역, 가끔 로그아웃과 로그인. 행동 사이에 1~3초 쉰다. 화면을 파싱해 실제 사용자처럼 링크와 숨은 칸을 따른다.
- 비밀번호는 실행할 때 무작위로 만들고 메모리에만 둔다. 끝날 때 자신이 담은 장바구니를 비운다. SIGTERM을 받으면 10초 안에 비우고 끝난다.
- 결과를 한 줄 JSON으로 출력한다: 요청 수, 실패 수, 실패율, p50, p95, p99, 주문 수. 경로는 `/products/{id}`처럼 묶는다. 예상한 응답(이미 비어 있는 장바구니로 주문 등)은 실패로 세지 않는다. 실패율이 1%를 넘거나 요청이 하나도 없으면 종료 코드 1
- 메모리 상한 128MB, 읽기 전용 파일 시스템

- [ ] 가짜 쇼핑몰로 테스트를 먼저 작성하고 구현한다: 위 흐름, 설정 범위, 실패율에 따른 종료 코드, SIGTERM, 로그에 이메일·비밀번호·쿠키가 없음. `services/loadgenerator/test.sh`가 통과한다.
- [ ] 개발 환경(`http://frontend:8080`, `polyglot-shop-dev_edge` 네트워크)에 사용자 10명으로 1분 실행해 실패율과 주문 수를 확인하고, 만든 계정과 주문을 지운다.

---

### T17: DB 백업·복원 (devops)

**파일:** `deploy/server/backup.sh`, `deploy/server/polyglot-shop-backup.{service,timer}`, `deploy/server/notify.sh`(`deploy.sh`의 `send`를 옮겨 함께 씀), `deploy/server/{deploy.sh,install.sh,polyglot-shop-deploy.service}`, `deploy/server/test_backup.sh`, `.github/workflows/pr.yml`, `docs/operations.md`

| 명령 | 동작 |
|---|---|
| `backup.sh` | `catalog_db`, `user_db`, `order_db`를 `backups/<YYYYMMDD-HHMMSS>/`에 저장 |
| `backup.sh list` | 백업 목록과 크기 |
| `backup.sh verify [이름]` | 임시 DB에 복원해 확인하고 지운다. 기본은 최신. 운영 DB는 바뀌지 않는다. |
| `backup.sh restore <이름> [DB...]` | 실제로 복원. 기본은 세 DB 모두 |
| `backup.sh check` | 최신 백업이 26시간보다 오래되면 한 번만 알림 |

- 저장: 컨테이너의 `pg_dump -Fc`를 쓴다. `.tmp` 폴더에 쓰고 `pg_restore --list`까지 확인한 뒤 이름을 바꾼다. 폴더 700, 파일 600
- 보관: 성공한 뒤에만 7일이 지난 것을 지운다. 최신 백업은 항상 남긴다. 이름 형식이 다른 폴더는 건드리지 않는다.
- 타이머: 매일 04:00(서버 시각), 꺼져 있었다면 켜진 뒤 실행(`Persistent`). `install.sh`는 DB가 떠 있고 백업이 하나도 없으면 바로 한 번 실행한다. `check`는 1분마다 도는 배포 서비스가 끝난 뒤 실행하고, 실패해도 배포에 영향이 없다.
- 배포와 겹치지 않게 같은 `lock`을 쓴다. 실패하면 이유와 함께 Discord로 즉시 알린다. 성공은 알리지 않는다.
- 복원 순서: 백업 파일 확인 → 확인 문구 입력(`--yes`로 생략) → 지금 상태를 먼저 백업 → 새 DB에 복원하고 `init.sh`와 같은 소유자·접속 권한 적용 → frontend, user, productcatalog, order 정지 → 이름을 바꿔 교체 → 서비스 시작과 상태 확인. 이전 DB는 `<DB>_before_restore`로 하나만 남기고 지우는 방법을 안내한다.
- `user_db`를 복원하면 세션을 모두 지운다. 이미 로그아웃한 세션이 되살아나는 것을 막는다.
- 복원 중 실패하면 원래 DB로 되돌리고 멈춘 서비스를 다시 켠다.

- [ ] 실제 PostgreSQL 컨테이너와 가짜 웹훅으로 실패 테스트를 먼저 작성한다: 백업 → 데이터 변경·삭제 → 복원하면 백업 시점과 같음, 서비스 계정으로 읽고 쓸 수 있고 다른 서비스 계정과 PUBLIC은 접속하지 못하며 monitor는 접속함, 세션이 비어 있음, 한 DB만 복원하면 나머지는 그대로, 손상된 파일은 시작 전에 거부, 복원 중 실패와 교체 중 실패 뒤 원래 데이터가 남고 서비스가 켜짐, `verify`가 운영 DB를 바꾸지 않고 임시 DB를 남기지 않음, 백업 실패 시 알림이 한 번 오고 불완전한 폴더와 삭제가 없음, 보관 규칙, `check`의 알림이 한 번만 오고 새 백업 뒤 초기화됨, 파일 권한, 비밀 값이 출력과 명령 인자에 없음
- [ ] 구현하고 `test_backup.sh`, `test_deploy.sh`, shellcheck, actionlint가 통과한다. CI의 배포 스크립트 테스트에 추가한다.
- [ ] 운영 안내서에 백업 확인, 복원 절차, 같은 서버에만 보관하는 한계와 다른 곳에 복사하는 방법을 적는다. 백업에는 이메일이 들어 있음을 밝힌다.

---

### T23: 추천·가상 트래픽 배포 연결 (devops)

**파일:** `deploy/compose.yaml`, `deploy/compose.dev.yaml`, `deploy/dev.sh`, `deploy/load.sh`, `observability/compose.yaml`(recommendation의 `OTEL_*`), `observability/alloy/config.alloy`, `observability/test.sh`(대상 수), `.github/`(필요한 경우), `docs/operations.md`

- [ ] `recommendation`(128MB)을 기존 서비스와 같은 방식으로 추가하고 Alloy가 점검하게 한다. frontend에 `RECOMMENDATION_ADDR`을 준다.
- [ ] `loadgenerator`(128MB)를 프로필 `load`로 추가한다. `restart: "no"`, 의존성 때문에 다른 서비스가 다시 만들어지지 않아야 한다. 보통의 `up`과 배포에서는 실행되지 않고, 실행 중에 배포가 와도 배포가 실패하지 않는다.
- [ ] `deploy/load.sh <운영|개발 구분> run|stop|clean`: 실행 전에 서버 여유 메모리가 700MB보다 적으면 거부한다. `run`은 끝나거나 중단되면 `clean`까지 한다. `clean`은 이메일이 `load-…@test.invalid` 형식인 회원과 그 주문, 장바구니만 지우고 지운 수를 출력한다. 비슷한 이름의 실제 회원(`load-a@example.com`, `xload-1@test.invalid`)이 남는 것을 확인한다.
- [ ] `dev.sh up` 뒤 smoke와 `phase1.sh`~`phase3.sh`, `test_deploy.sh`, `.github/scripts/test.sh`, `observability/test.sh`, shellcheck, actionlint가 통과한다. 운영 구성이 새 `.env` 값 없이 `config -q`를 통과하고, PostgreSQL과 Redis가 다시 만들어지지 않는다.

---

### T18: 대시보드·알림 기준 조정 (observability)

**파일:** `observability/`

- [ ] "쇼핑 현황" 대시보드: 가입 수, 주문 수(결과별), 담기 수, 배포 시점(서비스 버전이 바뀐 때). 주문 수는 `shop.orders`, 나머지는 gRPC 호출 지표를 쓴다. 서비스 코드는 바꾸지 않는다.
- [ ] Redis 대시보드: 상태, 메모리와 한도, 키 수, 지워진 키, 초당 명령. 언어마다 다른 DB 연결 지표를 확인해 모든 DB 서비스가 그래프에 나오게 한다.
- [ ] 알림 조정: 요청이 적을 때 한 번의 실패로 울리지 않게 오류율 알림에 "5분 동안 오류 3건 이상" 조건을 더한다. Redis 메모리가 한도의 90%를 5분 넘으면 알린다. 가상 트래픽을 실행해 잰 값으로 나머지 기준을 검토하고, 바꾸거나 그대로 둔 근거를 `docs/operations.md`에 적는다.
- [ ] 서버 메모리와 디스크 알림은 기준을 임시로 낮춘 설정으로 실제 발송과 해소를 확인한다(가짜 Discord 서버).
- [ ] 모든 패널의 쿼리가 오류 없이 값을 돌려주는지 자동으로 검사하고, 새 대시보드를 캡처해 확인한다. `observability/test.sh`가 통과한다.

---

### T19: 최종 시험 (qa)

**파일:** `tests/e2e/phase4.sh`, `.github/scripts/integration.sh`, `docs/verification/phase4.md`, `docs/verification/phase3.md`(팀장이 전달한 운영 결과만)

- [ ] `phase4.sh <쇼핑몰 주소> <Grafana 주소>`: 추천이 보이고 보고 있는 상품과 담은 상품이 빠짐, 추적이 frontend → recommendation → productcatalog로 이어짐, 새 대시보드가 있음. 만든 데이터는 지운다. CI에서도 실행하고, CI에서는 가상 트래픽도 30초 실행한다.
- [ ] 부하: 개발 환경에 사용자 30명으로 10분. 컨테이너별 최대 메모리, 재시작 0회, 실패율 1% 미만, frontend p95 1초 미만을 기록한다. 짧게 하면 메모리가 계속 느는지 알 수 없으므로 10분을 지킨다.
- [ ] 장애: 부하를 보내며 recommendation, cart, order, user, productcatalog, Redis, PostgreSQL을 하나씩 멈췄다 켠다. 설계 6절대로 나머지 기능이 동작하고, 켜면 재시작 없이 회복하며, 중복되거나 금액이 틀린 주문이 없음을 DB에서 확인한다.
- [ ] 복원: 주문이 있는 개발용 임시 구성에서 백업 → 삭제 → 복원 → 로그인과 주문 내역 확인
- [ ] 설계 11절의 완료 기준 8개를 표로 만들어 증거와 확인하지 못한 것을 적는다.
- [ ] 운영 배포 뒤의 확인(e2e, 짧은 부하, 백업 `verify`)은 팀장이 한다.

## 이번 단계에서 받아들이는 한계

- 백업은 같은 서버에만 있다. 디스크 고장에는 대비하지 못한다.
- 장바구니(Redis)는 백업하지 않는다.
- 가상 트래픽도 대시보드의 주문 수와 요청 수에 포함된다.
