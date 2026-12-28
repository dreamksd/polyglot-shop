# 3단계: 장바구니·주문 구현 계획

> **에이전트용:** 팀장이 `CLAUDE.md`의 방식으로 작업을 배정한다. 맡은 작업 절과 아래 "공통 규칙", "놓치기 쉬운 상황"을 모두 읽는다.

**목표:** 상품을 담고 주문해 내역을 확인하는 흐름을 만들고, 기존 배포·모니터링 경로로 운영한다.

**구조:** cart(C#)는 Redis에 장바구니를, order(Java)는 PostgreSQL `order_db`에 주문을 저장한다. order가 cart와 productcatalog를 직접 조회해 주문을 만든다. frontend(Go)가 화면과 비회원 쿠키를 맡는다.

**설계:** `docs/superpowers/specs/2026-12-24-polyglot-shop-design.md` (6절 장바구니·주문, 8절)
**계약:** `protos/shop/cart/v1/cart.proto`, `protos/shop/order/v1/order.proto`. 오류 코드와 한도는 주석이 기준이다.

## 공통 규칙

- 1단계 계획(`2026-12-24-phase1-foundation.md`)과 2단계 계획(`2026-12-27-phase2-user.md`)의 "공통 규칙"을 그대로 따른다.
- 비회원 장바구니 토큰은 세션 토큰처럼 다룬다. 로그, 추적, 지표, gRPC 오류 문구, Redis 키에 원문을 남기지 않는다. `user_id`, `order_id`, `product_id`는 남겨도 된다.
- 모든 gRPC 호출에 제한 시간을 둔다. 자동 재시도는 조회와, 계약에 다시 보내도 된다고 적힌 요청에만 한다.
- 서버의 `.env`에 새 필수 값을 추가하지 않는다. 추가하면 자동 배포가 멈춘다.

## 놓치기 쉬운 상황

1. 주문 버튼을 두 번 누르거나 두 탭에서 동시에 주문해도 같은 장바구니로 주문이 두 개 생기지 않는다. (T11, T13)
2. 주문하는 사이 다른 탭에서 담은 상품은 주문 뒤에도 장바구니에 남는다. (T10, T11)
3. 화면을 본 뒤 가격이나 장바구니가 바뀌면 주문하지 않고 새 합계를 다시 확인받는다. (T11, T12)
4. 로그인 쿠키가 있는데 user가 응답하지 않으면, 비회원으로 여기고 다른 장바구니를 보여주거나 담지 않는다. (T12)
5. 로그인 중 장바구니 합치기가 실패해도 로그인은 되고, 담아 둔 상품은 사라지지 않는다. (T12)

---

### T10: 장바구니 서비스 (cart)

**파일:** `services/cart/` (소스, 테스트, `Dockerfile`, 필요하면 `Dockerfile.dockerignore`, `test.sh`)

**사용:** `cart.proto`
**제공:** `cart:50051`의 `CartService`와 `grpc.health.v1.Health`(Redis가 끊기면 `NOT_SERVING`). 환경 변수 `REDIS_ADDR`(필수, 예: `redis:6379`), `PORT`(기본 50051). Compose 헬스체크 명령은 Dockerfile 주석에 적는다.

**정해진 값**
- .NET 10(LTS). 메모리 상한 160MB, 읽기 전용 파일 시스템
- 키: 회원 `cart:user:<uuid>`, 비회원 `cart:guest:<토큰의 SHA-256 16진수>`. 처음 담은 순서를 유지한다.
- 비회원 장바구니는 마지막으로 **바꾼** 뒤 7일에 만료된다. 회원 장바구니는 만료되지 않는다.
- 변경은 모두 Lua 스크립트 하나로 원자적으로 처리한다.
- `RemoveOrderedItems`는 처리한 `order_id`를 48시간 기억한다. 표시와 수량 빼기는 같은 스크립트에서 한다.
- Redis 명령 제한 시간 500ms. 재접속은 자동이며, 끊긴 동안 요청을 쌓아 두지 않고 `UNAVAILABLE`을 돌려준다.

- [ ] 실제 Redis를 쓰는 실패 테스트를 먼저 작성한다.
  - 담기, 같은 상품 더하기, 수량 변경, 0으로 빼기, 순서 유지, 없는 상품의 수량 변경은 `NOT_FOUND`
  - 98개에 2개를 더하거나 51번째 상품을 담으면 `FAILED_PRECONDITION`이고 내용이 그대로임
  - 수량 0·-1·100 담기, 101바이트 상품 ID, UUID가 아닌 `user_id`, 형식이 틀린 토큰, 소유자 없음은 `INVALID_ARGUMENT`
  - 합치기: 같은 상품은 더하고 99에서 멈춤. 다시 보내도 그대로이고 비회원 장바구니는 비어 있음. 50종류를 넘는 비회원 상품은 버림
  - `RemoveOrderedItems`: 3개 중 2개를 주문하면 1개가 남음, 새로 담은 상품은 남음, 같은 `order_id`를 두 번 보내도 한 번만 빠짐, 이미 뺀 상품이 있어도 성공
  - 동시에 50번 1개씩 담으면 정확히 50개. 만료는 비회원 키의 TTL이 7일이고 조회로 늘어나지 않으며, 회원 키에는 TTL이 없음을 확인
  - Redis가 끊기면 1초 안에 `UNAVAILABLE`, health는 `NOT_SERVING`, 돌아오면 재시작 없이 회복
  - Redis 키와 로그 전체에 토큰 원문이 없음
- [ ] 구현한다. gRPC 서버와 Redis 호출을 계측한다. 추적에 Redis 키의 값이나 스크립트 인자를 남기지 않는다.
- [ ] `services/cart/test.sh`가 통과한다. 런타임 이미지를 `--memory 160m --read-only`로 띄워 동시 요청을 보내도 죽지 않고, SIGTERM에 10초 안에 종료하는 것까지 확인한다.

---

### T11: 주문 서비스 (order)

**파일:** `services/order/` (소스, `migrations` 자원, 테스트, 빌드 파일, `Dockerfile`, 필요하면 `Dockerfile.dockerignore`, `test.sh`)

**사용:** `order.proto`, `cart.proto`의 `GetCart`·`RemoveOrderedItems`, `catalog.proto`의 `BatchGetProducts`. 테스트에는 가짜 cart와 catalog를 쓴다.
**제공:** `order:50051`의 `OrderService`와 `grpc.health.v1.Health`(자기 DB만 반영). 환경 변수 `DATABASE_URL`(필수, 다른 서비스와 같은 `postgres://order@postgres:5432/order_db?sslmode=disable` 형식, 비밀번호는 `PGPASSWORD`), `CART_ADDR`, `CATALOG_ADDR`(필수), `PORT`. Compose 헬스체크 명령은 Dockerfile 주석에 적는다.

**테이블**
- `orders(id uuid PK, user_id uuid, idempotency_key uuid, status text, total_krw bigint, created_at timestamptz, cart_cleared_at timestamptz null, UNIQUE(user_id, idempotency_key))`
- `order_items(order_id → orders, position int, product_id text, name text, unit_price_krw bigint, quantity int, PK(order_id, position))`
- 금액과 수량에 `CHECK`를 둔다. 사용자별 최신순 조회와 `cart_cleared_at IS NULL`에 인덱스를 둔다.

**정해진 값**
- Java 25(LTS). Spring 없이 grpc-java를 직접 쓴다. 메모리 상한 512MB, 읽기 전용 파일 시스템, 힙은 상한에 맞춰 명시한다. DB 연결은 최대 8개
- 제한 시간: cart와 catalog 호출 각 1초, DB 잠금 대기 3초. `CreateOrder` 전체는 5초 안에 답한다.
- 장바구니 비우기 재시도: 10초마다, 주문 후 24시간까지. 포기할 때는 ERROR 로그
- 지표: 카운터 `shop.orders`(`result`: created, replayed, rejected, failed)

**`CreateOrder` 순서**
1. 트랜잭션을 열고 사용자별 잠금(`pg_advisory_xact_lock`)을 얻는다. 잠금 대기가 길면 `UNAVAILABLE`
2. 같은 키의 주문이 있으면 그대로 돌려준다. 이때 cart와 catalog를 부르지 않는다.
3. 이 사용자의 주문 중 장바구니를 아직 비우지 못한 것이 있으면 먼저 비운다. 실패하면 `UNAVAILABLE`. 이미 주문한 상품이 다시 주문되는 것을 막는다.
4. 장바구니와 현재 가격을 조회하고 합계를 비교한 뒤 저장하고 커밋한다.
5. 커밋 뒤 `RemoveOrderedItems`를 부른다. 실패해도 주문은 성공이며 WARN 로그를 남기고 나중에 재시도한다.

- [ ] 실제 PostgreSQL을 쓰는 실패 테스트를 먼저 작성한다.
  - 주문하면 상품명, 단가, 수량, 합계가 저장되고, 이후 catalog의 가격과 이름이 바뀌어도 내역은 그대로임
  - 같은 키를 순서대로, 그리고 동시에 10번 보내도 주문은 1개이고 응답의 ID가 모두 같음
  - 서로 다른 키로 동시에 10번 보내도(가짜 cart는 실제처럼 수량을 뺌) 주문은 1개, 나머지는 `FAILED_PRECONDITION`
  - 합계가 다르면 `ABORTED`이고 저장하지 않음. 빈 장바구니와 catalog에 없는 상품은 `FAILED_PRECONDITION`
  - 비우기가 실패해도 주문은 성공하고 이후 재시도로 비워짐. 비우기 전에 새 키로 주문하면 먼저 비우고 빈 장바구니로 판단함. 프로세스를 재시작해도 재시도가 이어짐
  - 다른 사용자의 주문과 없는 주문의 코드와 문구가 같음. 목록은 최신순, limit/offset/total이 맞음
  - cart나 catalog가 멈추거나 늦으면 5초 안에 `UNAVAILABLE`이고 저장하지 않음
  - 저장 도중 실패하면 `orders`와 `order_items`가 모두 남지 않음
  - DB가 끊기면 health는 `NOT_SERVING`, 요청은 `UNAVAILABLE`이고 내부 오류를 노출하지 않으며, 돌아오면 재시작 없이 회복. 마이그레이션을 두 번 실행해도 결과가 같음
- [ ] 구현한다. DB 접속은 시작할 때 최대 30초 재시도한다. gRPC 서버와 클라이언트, DB 쿼리를 계측하되 쿼리 매개변수는 기록하지 않는다. 추적의 쿼리 속성 이름은 다른 서비스와 같은 `db.query.text`로 맞춘다.
- [ ] `services/order/test.sh`가 통과한다. 런타임 이미지를 `--memory 512m --read-only`로 띄워 30초 안에 정상이 되고, 동시 요청에도 죽지 않으며, SIGTERM에 10초 안에 종료하는 것까지 확인한다.

---

### T12: 장바구니·주문 화면 (frontend)

**파일:** `services/frontend/`

**사용:** `cart.proto`, `order.proto`. 테스트와 화면 확인에는 가짜 서버를 쓴다(기존 가짜 user 방식).
**제공:** 새 필수 환경 변수 `CART_ADDR`, `ORDER_ADDR`

| 경로 | 동작 |
|---|---|
| 상품 상세 | 수량(1~99, 기본 1)과 "장바구니에 담기" |
| `GET /cart` | 상품명, 단가, 수량, 소계, 합계. 수량 변경, 빼기, "주문하기" |
| `POST /cart/items` | `product_id`, `quantity`. catalog에 있는 상품인지 확인하고 담은 뒤 `/cart`로 303 |
| `POST /cart/items/{id}` | `quantity`로 바꾸고 `/cart`로 303. 0이면 뺀다. |
| `GET /checkout` | 주문할 상품과 합계 확인, "주문하기". 로그인하지 않았으면 `/login?next=/checkout`으로 303 |
| `POST /orders` | 성공하면 `/orders/{주문 ID}`로 303 |
| `GET /orders`, `GET /orders/{id}` | 내역(한 쪽에 10개)과 상세. 로그인 필요 |

**정해진 값**
- 쿠키 `cart`: 비회원이 처음 담을 때 무작위 32바이트 base64url로 발급. 속성은 `session`과 같고 만료는 바꿀 때마다 7일 뒤로 늘린다. 형식이 틀린 값은 없는 것으로 본다. 조회만으로는 발급하지 않는다.
- 가입과 로그인에 성공하면 `cart` 쿠키의 장바구니를 합친다(제한 1초). 성공하면 쿠키를 지운다. 실패하면 쿠키를 남기고, 로그인한 채 `/cart`, `/checkout`을 열거나 상품을 담을 때 다시 합친다. 그때도 실패하면 503
- 로그인 여부를 알 수 없으면(user 무응답) 장바구니와 주문 화면은 503. 쿠키는 지우지 않는다.
- 제한 시간: cart 1초, 주문 생성 6초, 주문 조회 2초. 담기와 주문 생성은 자동 재시도하지 않는다.
- 주문 화면을 열 때마다 새 UUID를 숨은 칸 `idempotency_key`에, 보여준 합계를 `expected_total`에 넣는다. 화면에서 온 가격은 이 비교에만 쓴다.
- `POST /orders`의 `ABORTED`는 409로 새 합계와 새 키가 담긴 주문 화면과 "가격이나 장바구니가 바뀌었습니다" 안내, `FAILED_PRECONDITION`은 `/cart`로 303, 503이나 시간 초과는 "주문이 접수되었는지 주문 내역에서 먼저 확인하세요" 안내와 요청 ID, **같은 키로** 다시 시도하는 버튼
- catalog에 없는 상품이 담겨 있으면 "판매하지 않는 상품"으로 표시하고 합계에서 빼며, 뺄 때까지 주문 버튼을 막는다.
- 상단에 "장바구니"를 항상, "주문 내역"은 로그인 상태에서 보여준다. 담은 개수는 표시하지 않는다.
- 장바구니와 주문 화면은 항상 `Cache-Control: no-store`. 상태는 "주문 접수"로 표시하고, 결제와 배송이 없다는 점을 주문 화면에 한 줄로 알린다.

- [ ] 실패 테스트를 먼저 작성한다.
  - 비회원 담기·변경·빼기, 쿠키 발급과 속성, 잘못된 수량 400, 없는 상품 404, 한도 초과 409 안내
  - 로그인과 가입 뒤 합치기, 합치기 실패 뒤 다시 합치기, 로그인 상태에서는 회원 장바구니를 씀
  - user 무응답이면 cart를 부르지 않고 503
  - 비로그인 `/checkout`, `/orders`는 로그인 화면으로, `POST /orders`는 `/login?next=/checkout`으로 이동. 로그인 뒤 `/checkout`으로 돌아옴
  - 주문 성공, `ABORTED`, `FAILED_PRECONDITION`, `UNAVAILABLE`, 시간 초과의 화면과 키
  - 다른 사용자의 주문은 404. 새 POST 3종도 다른 출처면 403이고 뒤 서비스를 부르지 않음
  - cart나 order가 멈춰도 `/products`는 200. 상품명에 HTML이 있어도 이스케이프됨. 로그에 장바구니 토큰이 없음
- [ ] 구현한다. 기존 화면의 모양을 따르고 자바스크립트는 쓰지 않는다. 버튼과 수량 칸에 상품명을 포함한 라벨을 둔다.
- [ ] `services/frontend/test.sh`가 통과하고, 장바구니(빈 상태 포함), 주문 확인, 내역, 상세를 데스크톱과 모바일(375px)로 캡처해 확인한다.

---

### T22: 구매 서비스 배포·모니터링 연결 (devops)

**파일:** `deploy/compose.yaml`, `deploy/compose.dev.yaml`, `deploy/dev.sh`, `observability/compose.yaml`(cart와 order의 `OTEL_*`, Alloy 네트워크), `observability/alloy/config.alloy`(점검 target과 Redis 지표), `observability/test.sh`(이미지 변수와 정상 대상 수), `.github/`(필요한 경우), `docs/operations.md`

**사용:** T10, T11의 이미지와 헬스체크, T12의 새 환경 변수. 이미지 변수는 `CART_IMAGE`, `ORDER_IMAGE`

- [ ] `redis`: 상한 128MB(한계 시험에서 96MB를 넘겨 올림), AOF(`everysec`), 볼륨 `redis-data`, `maxmemory 48mb`, `volatile-ttl`. 메모리가 차면 만료 시간이 있는 비회원 장바구니만 지워지고 회원 장바구니는 남는다. 비밀번호 대신 cart, redis, Alloy만 들어가는 내부 네트워크 `cart-data`에 두고 포트는 열지 않는다. 다른 서비스와 같은 보안 설정과 헬스체크
- [ ] `cart`(160MB), `order`(512MB)를 기존 서비스와 같은 방식으로 추가하고, frontend에 `CART_ADDR`, `ORDER_ADDR`을 준다. `postgres` 서비스 정의는 바꾸지 않는다.
- [ ] Alloy가 cart와 order를 점검하고 Redis의 상태, 메모리, 키 수, 제거된 키 수, 명령 수를 `service="redis"`로 수집한다. Redis가 멈추면 기존 중단 알림에 걸려야 한다. 대시보드 화면은 T18에서 만든다.
- [ ] 확인: `dev.sh up` 후 smoke, `phase1.sh`, `phase2.sh` 통과. PostgreSQL이 다시 만들어지지 않음. frontend 컨테이너에서 Redis에 접속할 수 없음. 담기부터 주문까지 한 추적에 frontend → order → cart, productcatalog, DB가 이어짐. 컨테이너별 실제 메모리 기록
- [ ] `deploy/server/test_deploy.sh`, `.github/scripts/test.sh`, `observability/test.sh`, shellcheck, actionlint가 통과한다. `.env`에 새 값 없이 운영 구성이 `config -q`를 통과한다.

---

### T13: 구매 흐름 검증 (qa)

**파일:** `tests/e2e/phase3.sh`, `.github/scripts/integration.sh`(3단계 추가), `docs/verification/phase3.md`, `docs/verification/phase2.md`(팀장이 전달한 운영 확인 결과만)

- [ ] `phase3.sh <쇼핑몰 주소> <Grafana 주소>`: 비회원 담기 → 가입하며 합치기 → 수량 변경 → 주문 → 장바구니 비워짐 → 내역과 상세의 금액 일치 → 같은 키로 다시 보내도 주문 1개 → 조작한 합계는 409 → 다른 회원은 404 → 다른 출처 POST 403. 추적이 frontend → order → cart, productcatalog, DB로 이어지고 로그와 추적에 세션과 장바구니 토큰, 이메일이 없음을 확인한다. 끝나면 이번에 만든 계정, 주문, 장바구니만 지운다. 공통 코드는 `phase2.sh`와 나눠 쓰되 기존 확인을 줄이지 않는다.
- [ ] CI 통합 테스트에서 `phase3.sh`도 실행한다.
- [ ] 개발 환경에서 확인한다: 같은 화면을 동시에 여러 번 제출해도 주문 1개, cart·order·Redis·PostgreSQL을 재시작해도 장바구니와 주문이 남음, cart·order·Redis를 각각 멈췄을 때 상품 화면은 열리고 해당 기능만 503이며 중단 알림 상태가 됨, 다시 켜면 회복
- [ ] 운영 배포 뒤의 확인은 팀장이 `phase1.sh`~`phase3.sh`로 한다. 확인하지 못한 항목은 통과로 적지 않는다.

## 이번 단계에서 받아들이는 한계

- Redis는 1초마다 디스크에 쓰므로 서버가 갑자기 꺼지면 마지막 1초의 장바구니 변경이 사라질 수 있다. 주문은 PostgreSQL에 커밋된 뒤에만 성공으로 답한다.
- 재고, 주문 취소, 결제, 배송이 없다. 주문하면 "주문 접수" 상태로 남는다.
- 주문 수 그래프와 Redis 대시보드는 T18에서 추가한다. 지표는 이번에 수집한다.
