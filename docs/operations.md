# 운영 안내서

`main`에 반영하면 GitHub Actions가 검사, 빌드, 통합 테스트를 거쳐 `deploy` 브랜치를 갱신한다. 서버는 1분마다 이 브랜치를 확인해 배포하고, 실패하면 이전 버전으로 되돌린다.

서버의 파일은 모두 `~/polyglot-shop-deploy/`에 있다.

| 이름 | 내용 |
|---|---|
| `.env` | 비밀 값과 서버 설정 (권한 600). 유일한 원본이므로 안전한 곳에 따로 보관한다. |
| `current` | 마지막으로 성공한 버전 |
| `live` | Compose가 실제로 쓰는 버전. 배포 중이 아니면 `current`와 같다. |
| `releases/` | 최근 버전 3개. 이름은 `main` 커밋이다. |
| `configs/` | 여러 버전이 함께 쓰는 설정. 직접 고치거나 지우지 않는다. |
| `failed` | 실패해서 다시 시도하지 않는 버전과 이유 |
| `fetch-delay` | 새 버전을 받지 못하기 시작한 시각과 알림 여부. 받기에 성공하면 자동으로 지워진다. |
| `backups/` | DB 백업. 폴더 이름은 백업한 시각이다. **회원 이메일과 비밀번호 해시가 들어 있다.** (권한 700) |
| `backup-check` | 백업 지연을 알렸는지. 새 백업이 생기면 자동으로 지워진다. |
| `restoring` | 복원이나 백업 확인을 하는 동안만 있다. 직접 지우지 않는다. |
| `PAUSE` | 이 파일이 있으면 자동 배포를 멈춘다. |

## 설치

### 1. GitHub (처음 한 번)

1. 퍼블릭 저장소를 만들고 Settings → Advanced Security에서 Secret scanning과 Push protection을 켠다.
2. Settings → Actions → General
   - Workflow permissions는 **Read repository contents**로 둔다. 필요한 쓰기 권한은 워크플로가 작업별로 요청한다.
   - 외부 PR은 승인한 뒤에만 실행되게 한다.
3. `main`을 푸시하고 Actions의 "배포 준비"가 끝나는지 확인한다. `deploy` 브랜치는 자동으로 생긴다.
4. 아래 "GHCR 패키지 공개"를 확인한다.

`deploy` 브랜치는 CI만 갱신한다. 보호 규칙을 건다면 GitHub Actions의 푸시는 막지 않아야 한다.

### 2. GHCR 패키지 공개

GHCR은 처음 올린 이미지를 비공개로 만들 수 있다. 서버는 로그인 없이 받으므로 서비스마다 한 번씩 공개로 바꾼다.

- **증상:** Actions에 "패키지가 비공개라 서버가 받을 수 없습니다" 경고가 나온다. 서버 기록에는 `unauthorized` 또는 `denied`와 "이미지 pull 실패. 다음 주기에 다시 시도"가 1분마다 반복된다. 실행 중인 버전은 그대로이고, 15분 이상 이어지면 Discord에 "배포 지연, 새 버전을 받지 못함 … 이미지 pull 실패"가 한 번 온다.
- **해결:** GitHub 프로필 → Packages → `polyglot-shop/<서비스>` → Package settings → Change visibility → **Public**. 서버는 다음 주기에 스스로 배포하고, 지연 알림을 보냈다면 "새 버전 받기 정상화"도 보낸다.
- **확인:** `docker logout ghcr.io` 후 `docker manifest inspect <release.env의 이미지 주소>`가 성공해야 한다.

`loadgenerator`는 배포에 쓰이지 않아 비공개여도 배포는 성공한다. 대신 아래 `load.sh`가 "loadgenerator 이미지를 받지 못함"으로 멈춘다.

공개로 바꾼 패키지는 다시 비공개로 바꿀 수 없다. 새 서비스를 추가할 때도 같은 일을 한다.

### 3. 서버

Docker(Compose 포함), git, curl이 있고 `docker` 명령을 쓸 수 있는 일반 사용자로 실행한다.

```bash
git clone https://github.com/dreamksd/polyglot-shop.git && cd polyglot-shop
deploy/server/install.sh
sudo loginctl enable-linger "$USER"   # install.sh가 안내할 때만. 로그아웃해도 자동 배포가 돌게 한다.
```

`install.sh`는 무작위 비밀번호로 `.env`를 만들고 배포와 백업 타이머를 켠다. DB가 떠 있는데 백업이 하나도 없으면 바로 한 번 백업한다. 다시 실행해도 `.env`, 배포 기록, 백업은 바뀌지 않는다. **`deploy/server/`의 파일이 바뀌면 서버에서 `git pull` 후 `install.sh`를 다시 실행해야 반영된다.** 나머지 설정은 자동 배포에 포함된다.

`.env`에서 필요한 값을 고친 뒤 [반영](#env를-고친-뒤-반영)한다.

- 외부에 공개: `HTTP_BIND=0.0.0.0`
- 도메인과 HTTPS: 도메인이 이 서버를 가리키고 80, 443 포트가 열린 상태에서 `SITE_ADDRESS=shop.example.com`. 배포 확인도 이 도메인의 HTTPS와 인증서까지 검사하므로, 인증서를 받지 못하면 배포가 실패로 처리된다.
- 알림: `DISCORD_WEBHOOK_URL`. 비워 두면 알림만 꺼진다.

## 상태 보기

```bash
systemctl --user list-timers polyglot-shop-deploy.timer   # 다음 실행 시각
journalctl --user -u polyglot-shop-deploy -n 100          # 배포 기록
readlink ~/polyglot-shop-deploy/current                   # 실행 중인 버전
cat ~/polyglot-shop-deploy/failed                         # 실패한 버전과 이유
docker ps -a --filter name=polyglot-shop-                 # 컨테이너 상태
docker logs --tail 100 polyglot-shop-frontend-1
```

| 알림 | 뜻과 할 일 |
|---|---|
| 배포 성공 | 할 일 없음 |
| 배포 실패, 이전 버전 …(으)로 복구함 | 서비스는 이전 버전으로 동작한다. 원인을 고쳐 `main`에 반영한다. |
| 배포 실패, 실행 중인 버전 유지 | 대개 `.env`에 새로 필요한 값이 없다. 채운 뒤 아래처럼 다시 시도한다. |
| 첫 배포 실패, 되돌릴 버전 없음 | 되돌릴 버전이 없다. 컨테이너 로그를 확인한다. |
| 배포 지연, 새 버전을 받지 못함 | 15분 이상 받지 못했다. 서비스는 실행 중인 버전으로 계속 동작한다. 아래에서 단계별 원인을 확인한다. |
| 새 버전 받기 정상화 | 지연이 풀렸다. 할 일 없음 |
| 복구 실패, 직접 확인 필요 | **서비스가 멈췄을 수 있다.** 바로 "수동 복구"를 한다. |

백업과 복원 알림은 [DB 백업과 복원](#db-백업과-복원)에 있다.

새 버전을 받지 못하면 `failed`에 기록하지 않고 1분마다 다시 시도한다. 15분 이상 이어질 때만 한 번 알리며, 일시 정지한 시간은 세지 않는다. 자세한 오류는 배포 기록에 있다.

| 지연 단계 | 먼저 확인할 것 |
|---|---|
| git fetch 실패 | 서버의 인터넷 연결, GitHub 상태, 저장소 주소와 `deploy` 브랜치 |
| RELEASE 이상 | `deploy` 브랜치를 직접 고쳤는지. CI가 만든 커밋으로 되돌린다. |
| 버전 파일 준비 실패 | 디스크 여유 공간(`df -h ~`)과 `~/polyglot-shop-deploy/`의 권한 |
| 이미지 pull 실패 | GHCR 패키지 공개 여부, 디스크 여유 공간 |

실패한 버전을 다시 시도하려면 기록을 지운다.

```bash
sed -i '/^<커밋>/d' ~/polyglot-shop-deploy/failed
```

## 일시 정지

```bash
touch ~/polyglot-shop-deploy/PAUSE   # 멈춤. 이미 시작한 배포는 끝까지 진행한다.
rm ~/polyglot-shop-deploy/PAUSE      # 다시 시작. 1분 안에 최신 버전을 배포한다.
```

## 수동 복구

```bash
~/polyglot-shop-deploy/bin/deploy.sh rollback          # 직전 버전으로
ls -t ~/polyglot-shop-deploy/releases                  # 남아 있는 버전
~/polyglot-shop-deploy/bin/deploy.sh rollback <커밋>   # 40자 커밋으로 지정
```

되돌리기 전 버전은 `failed`에 기록되어 다시 배포되지 않는다. 다음 새 버전부터 자동 배포가 이어지므로, 원인을 고치거나 `git revert`로 되돌린 커밋을 `main`에 반영한다. 새 버전도 막으려면 먼저 일시 정지한다.

DB는 되돌리지 않는다. 데이터까지 되돌려야 하면 [DB 백업과 복원](#db-백업과-복원)을 따른다. 그래서 DB 변경은 직전 버전 코드에서도 동작하게 작성해야 한다.

## .env를 고친 뒤 반영

```bash
~/polyglot-shop-deploy/bin/deploy.sh apply
```

현재 버전을 새 값으로 다시 띄우고 상태를 확인한다. 값이 바뀐 컨테이너만 다시 만들어진다. 실패해도 `.env`는 자동으로 되돌리지 않으므로 직접 고친 뒤 다시 실행한다.

## Grafana 접속

기본은 서버의 `127.0.0.1`에만 열려 있다. 다른 기기에서 보는 방법은 두 가지다.

**같은 네트워크에서 바로 접속:** 서버의 `.env`에 `GRAFANA_BIND=0.0.0.0`을 적고 [반영](#env를-고친-뒤-반영)한 뒤 `http://<서버의 내부망 IP>:3000`을 연다. HTTP라 비밀번호가 암호화되지 않으므로 믿을 수 있는 네트워크에서만 쓴다. Docker가 연 포트는 ufw 규칙으로 막히지 않는다. 다시 닫으려면 `127.0.0.1`로 바꾸고 반영한다.

**SSH 터널:** `.env`를 바꾸지 않고 내 컴퓨터에서 터널을 만든다.

```bash
ssh -L 3000:127.0.0.1:3000 <사용자>@<서버>
```

http://127.0.0.1:3000 에 `admin`과 서버 `.env`의 `GRAFANA_ADMIN_PASSWORD`로 로그인한다. `.env`에서 `GRAFANA_PORT`를 바꿨다면 두 번째 3000을 그 값으로 바꾼다.

## 모니터링 알림 기준

Grafana가 30초마다 확인해 Discord로 알리고, 풀리면 해소 알림을 보낸다. 규칙은 `observability/grafana/provisioning/alerting/rules.yaml`에 있다. 서버의 파일을 직접 고치지 말고 저장소에서 바꿔 배포한다.

| 알림 | 기준 |
|---|---|
| 서비스 중단 | 상태 점검 실패가 2분 지속 |
| 모니터링 중단 | 2분 동안 Prometheus를 조회하지 못함 |
| 높은 오류율 | 5분 동안 오류 3건 이상이면서 5% 초과, 5분 지속 |
| 느린 응답 | frontend p95 1초 초과, 5분 지속 |
| 서버 메모리 부족 | 90% 초과, 5분 지속 |
| Redis 메모리 부족 | 한도(48MB)의 90% 초과, 5분 지속 |
| 컨테이너 반복 재시작 | 같은 컨테이너가 15분 안에 3번 이상 |
| 디스크 부족 | 80% 초과 |

### 기준의 근거

2026-12-29에 개발 환경에서 가상 트래픽을 5분씩 실행해 쟀다. 같은 서버에서 운영과 개발 환경이 함께 떠 있었으므로 서버 메모리와 CPU는 둘을 합친 값이다.

| 항목 | 사용자 10명 | 사용자 30명 | 기준 |
|---|---|---|---|
| 요청 | 초당 6.5건 | 초당 21건 | |
| 서버 오류(5xx, gRPC 오류) | 0건 | 0건 | 3건, 5% |
| frontend p95(1분 단위 최댓값) | 0.03초 | 0.04초 | 1초 |
| 서버 메모리 최댓값 | 60% | 63% | 90% |
| Redis 메모리 최댓값 | 2.9% | 3.0% | 90% |
| 컨테이너 재시작 | 0번 | 0번 | 3번 |
| 디스크 | 7% | 7% | 80% |

- **오류율(바꿈):** 요청이 5분에 20건보다 적으면 한 번의 실패로 5%를 넘어서 3건 조건을 더했다. 대신 요청이 5분에 3건도 안 될 때는 모두 실패해도 이 알림은 오지 않는다. 서비스가 멈춘 것은 서비스 중단 알림이 따로 잡는다.
- **Redis 메모리(추가):** 가득 차면 비회원 장바구니가 지워지고, 그다음에는 담기가 실패한다. 지워지기 전에 `--maxmemory`를 늘릴 시간을 두려고 90%로 정했다.
- **느린 응답(유지):** 평소의 20배가 넘어 정상 부하로는 울리지 않는다. 손님이 느리다고 느끼는 1초를 그대로 둔다.
- **서버 메모리(유지):** 최근 5일의 최댓값도 78%였다. 90%면 7.3GB 중 약 700MB가 남아 가상 트래픽을 막는 기준과 비슷하다.
- **서비스 중단, 반복 재시작(유지):** 같은 서비스를 연달아 네 번 새로 만들어도 재시작으로 세지 않았고, 서비스를 멈추면 3분 안에 알림이 왔다.
- **디스크(유지):** 사용량이 기준과 멀어 조정할 근거가 없다. 80%면 약 150GB가 남아 정리할 시간이 충분하다.

부하가 정상일 때의 값만 잰 것이라 실제 장애에서 기준이 너무 늦지는 않은지는 운영하면서 확인한다. 서버 자체가 꺼지면 이 알림도 오지 않는다.

## 장바구니 저장소(Redis)

장바구니는 `redis-data` 볼륨에 남아 재시작과 배포 뒤에도 유지된다. 1초마다 디스크에 쓰므로 서버가 갑자기 꺼지면 마지막 1초의 변경은 사라질 수 있다. 비밀번호가 없는 대신 내부 네트워크 `cart-data`에 두어 cart와 Alloy만 접속한다. 이 네트워크에 다른 서비스를 넣거나 포트를 열지 않는다.

```bash
docker exec polyglot-shop-redis-1 redis-cli info memory     # used_memory가 maxmemory(48MB)에 가까운지
docker exec polyglot-shop-redis-1 redis-cli info stats      # evicted_keys: 메모리가 차서 지운 비회원 장바구니 수
```

메모리가 차면 만료가 가까운 비회원 장바구니부터 지운다. 회원 장바구니와 주문 처리 기록(`cart:orders:<회원 ID>`, 주문한 회원마다 하나)은 지우지 않으므로, 이것만으로 가득 차면 담기가 503으로 실패한다. 한도의 90%를 5분 넘게 쓰면 알림이 오고, Grafana의 Redis 대시보드에서 추이를 볼 수 있다. 그때는 `deploy/compose.yaml`에서 redis의 `--maxmemory`와 `mem_limit`를 함께 늘린다. 디스크에 다시 쓰는 동안 메모리를 더 쓰므로 `mem_limit`는 `--maxmemory`의 두 배 이상으로 둔다.

## DB 백업과 복원

매일 04:00에 `catalog_db`, `user_db`, `order_db`를 저장하고 7일이 지난 것을 지운다. 서버가 꺼져 있었다면 켜진 뒤 저장한다. 실패하면 기존 백업은 지우지 않는다. 장바구니(Redis)는 백업하지 않는다.

```bash
~/polyglot-shop-deploy/bin/backup.sh list                 # 백업 목록과 크기
~/polyglot-shop-deploy/bin/backup.sh                      # 지금 백업
~/polyglot-shop-deploy/bin/backup.sh verify               # 최신 백업을 임시 DB에 복원해 확인. 운영 DB는 그대로다.
systemctl --user list-timers polyglot-shop-backup.timer   # 다음 실행 시각
journalctl --user -u polyglot-shop-backup -n 50           # 백업 기록
```

백업이 있어도 복원되지 않으면 소용없으므로 한 달에 한 번과 DB 구조를 바꾼 뒤에 `verify`를 실행한다. 표마다 행 수가 나온다.

### 복원

```bash
~/polyglot-shop-deploy/bin/backup.sh restore <이름>            # 세 DB 모두
~/polyglot-shop-deploy/bin/backup.sh restore <이름> order_db   # 하나만
```

백업 이름을 한 번 더 입력하면 시작한다(`--yes`로 생략). 새 DB를 다 만든 뒤에만 쇼핑몰을 멈추고 바꾼다.

- **백업한 뒤의 주문과 가입은 사라진다.** 복원을 시작할 때의 상태는 새 백업과 `<DB>_before_restore`로 남고, 되돌리는 명령이 끝에 나온다.
- DB를 따로 복원하면 서로 어긋날 수 있다. `user_db`만 되돌리면 그 뒤에 가입한 회원의 주문은 주인 없이 남는다.
- `user_db`를 복원하면 모든 회원이 로그아웃된다. 이미 로그아웃한 세션이 되살아나는 것을 막기 위해서다.
- 실패하거나 중단하면 원래 데이터로 되돌리고 서비스를 다시 켠다. 강제로 끝났거나 서버가 꺼졌다면 1분마다 도는 배포 서비스가 `backup.sh check`로 정리한다. 그때까지 배포는 멈춘다.
- 복원 전 DB는 다음 복원 때까지 디스크를 차지한다. 확인이 끝나면 지운다.

```bash
docker exec polyglot-shop-postgres-1 dropdb -U postgres order_db_before_restore
```

DB 자체가 없어졌다면 복원이 "운영 DB가 없음"으로 멈춘다. 빈 DB를 만든 뒤 다시 실행한다.

```bash
docker exec polyglot-shop-postgres-1 createdb -U postgres -O order order_db   # 소유자는 catalog, user, order
```

| 알림 | 뜻과 할 일 |
|---|---|
| 백업 실패 | 이유를 고친 뒤 `backup.sh`를 실행한다. 기존 백업은 그대로다. 대개 디스크 여유 공간이나 멈춘 DB가 원인이다. |
| 백업 지연 | 26시간 넘게 새 백업이 없다. 타이머가 켜져 있는지 확인하고 `backup.sh`를 실행한다. |
| 오래된 백업을 지우지 못함 | 새 백업은 정상이다. `backups/`의 권한을 확인한다. |
| 복원 실패, 원래 데이터 유지 | 서비스는 원래 데이터로 동작한다. 이유를 확인한다. |
| 복원했지만 확인 필요 | 복원된 데이터를 쓰고 있다. 적힌 서비스의 컨테이너 상태와 로그를 확인한다. |
| 복원 실패, 정리하지 못함 / 중단된 복원을 정리하지 못함 | **쇼핑몰이 멈춰 있을 수 있다.** DB 컨테이너가 떠 있는지 확인한다. 1분마다 다시 시도하고, 끝나면 알린다. |
| 중단된 복원을 정리함 | 원래 데이터와 복원된 데이터 중 무엇을 쓰는지 적혀 있다. |

### 다른 곳에 복사

백업은 **같은 서버에만 있어 디스크가 고장 나거나 서버를 잃으면 함께 사라진다.** 중요한 시점에는 다른 컴퓨터에서 가져온다. 개인정보가 들어 있으므로 암호화된 디스크에 두고, 저장소나 메신저에 올리지 않으며, 필요 없어지면 지운다. `.env`도 백업에 들어 있지 않으니 따로 보관한다.

```bash
(umask 077 && rsync -a <사용자>@<서버>:polyglot-shop-deploy/backups/<이름> ./)
```

복원하려면 폴더째 서버의 `backups/`에 같은 이름으로 넣는다. 파일이 바뀌었거나 빠졌으면 시작하기 전에 거부한다. 7일이 지난 이름이면 다음 백업 때 지워지므로 바로 복원한다.

## 가상 트래픽

실제 사용자처럼 둘러보고, 가입하고, 주문하는 컨테이너를 잠시 실행한다. 배포로는 실행되지 않는다.

```bash
~/polyglot-shop-deploy/live/deploy/load.sh prod run     # 사용자 10명으로 5분. Ctrl+C로 멈춘다.
~/polyglot-shop-deploy/live/deploy/load.sh prod stop    # 다른 터미널에서 멈춘다.
~/polyglot-shop-deploy/live/deploy/load.sh prod clean   # 앞선 실행이 남긴 데이터를 지운다.
LOAD_USERS=30 LOAD_DURATION_SECONDS=600 ~/polyglot-shop-deploy/live/deploy/load.sh prod run
```

개발 환경은 저장소에서 `deploy/load.sh dev run`이다.

| 환경 변수 | 기본값 | 내용 |
|---|---|---|
| `LOAD_USERS` | 10 (1~100) | 동시 사용자 |
| `LOAD_MEMBERS` | 3 (0~10) | 그중 가입해 주문하는 사용자. 가입 제한(IP마다 1시간 30회)에 세어진다. |
| `LOAD_DURATION_SECONDS` | 300 (10~3600) | 실행 시간(초) |

- 끝나면 요청 수, 실패율, 응답 시간, 주문 수가 JSON 한 줄로 나온다. 실패율이 1%를 넘으면 종료 코드가 1이다.
- 서버의 여유 메모리가 700MB보다 적으면 실행하지 않는다. 한 번에 하나만 실행된다.
- 끝나거나 중단되면 만든 회원, 주문, 장바구니를 지우고 수를 알려 준다. 이메일이 정확히 `load-<실행 ID>-<번호>@test.invalid`인 회원만 대상이다. 터미널이 강제로 끝났다면 가상 트래픽은 정해진 시간까지 계속되므로 `stop`을 실행한다.
- 정상으로 끝나면 비회원 장바구니도 스스로 비운다. 강제로 끝나 남은 비회원 장바구니는 실제 손님의 것과 구분할 수 없어 지우지 않고, 만료되면 사라진다.
- 실행 중에 새 버전이 배포되어도 배포와 가상 트래픽 모두 계속된다. 서비스가 바뀌는 동안의 실패는 결과에 포함된다.
- 대시보드의 요청 수와 주문 수에도 포함된다. 로그는 Loki에서 `{service="loadgenerator"}`로 본다.

### 웹페이지에서 실행

`http://<서버 IP>:8091`에서 동시 사용자(1~100명)와 시간(1~10분)을 골라 운영 쇼핑몰에 실행한다. 안에서는 위의 `load.sh prod run`을 쓰므로 제한과 정리가 같다. `install.sh`가 설치하고 부팅할 때 켜진다.

```bash
grep PASSWORD ~/polyglot-shop-deploy/loadtest.env    # 시작과 중지에 필요한 비밀번호
systemctl --user restart polyglot-shop-loadtest      # loadtest.env를 고친 뒤
journalctl --user -u polyglot-shop-loadtest -n 50
```

- 처음에는 이 컴퓨터에서만 열린다. 다른 기기에서도 보려면 `loadtest.env`의 `LOADTEST_HOST`를 `0.0.0.0`으로 바꾼다. 보는 것은 비밀번호 없이 된다.
- 주문하는 회원은 용량과 관계없이 최대 5명이다. 가입 제한(IP마다 1시간 30회) 때문이며, 넘으면 비회원으로 쇼핑한다.
- p95는 끝날 때 장바구니를 한꺼번에 비우는 요청을 뺀 값이다. CPU와 메모리는 서버 전체의 값이다.
- "서비스 연결과 트래픽"은 Prometheus의 최근 45초 평균이다. 서비스가 지표를 15초마다 보내므로 조금 늦게 바뀐다. `손님 → frontend`에는 실제 방문자와 가상 손님이 모두 들어간다. 컨테이너 상태는 5초마다 확인한다.
- 서비스끼리의 연결이 바뀌면 `deploy/server/loadtest/index.html`의 `NODES`, `EDGES`와 `server.py`의 `SERVICES`도 고친다.
- 페이지 서버를 멈추면 실행 중인 시험도 멈추고 데이터를 지운다. 강제로 끝나 시험이 남았으면 페이지의 중지 단추가 `load.sh prod stop`을 실행한다.

## 비밀 값 교체

비밀 값을 명령 인자, 저장소, 메신저에 적지 않는다.

### DB 비밀번호

`.env`의 DB 비밀번호는 **빈 볼륨에서 DB를 처음 만들 때만** 적용된다. `.env`만 바꾸면 서비스가 접속하지 못하므로 DB 계정의 비밀번호를 먼저 바꾼다.

1. 새 값을 만든다: `openssl rand -hex 24`
2. DB에서 바꾼다. 값을 두 번 물어본다.

   ```bash
   docker exec -it polyglot-shop-postgres-1 psql -U postgres -c '\password catalog'
   ```

   `\password`는 `ALTER ROLE ... PASSWORD`를 대신 실행하면서 값을 해시로 바꿔 보내므로 비밀번호가 로그에 남지 않는다. `ALTER ROLE "catalog" PASSWORD '...'`를 직접 입력하지 않는다.
3. `.env`의 해당 값을 같은 값으로 고치고 `deploy.sh apply`를 실행한다. DB 컨테이너도 다시 만들어져 수 초간 끊긴다. 2번과 3번 사이에는 새 DB 접속이 실패할 수 있으니 이어서 진행한다.

| `.env` | 계정 |
|---|---|
| `POSTGRES_PASSWORD` | `postgres` |
| `CATALOG_DB_PASSWORD` | `catalog` |
| `USER_DB_PASSWORD` | `user` |
| `ORDER_DB_PASSWORD` | `order` |
| `MONITOR_DB_PASSWORD` | `monitor` |

`user`와 `order`는 예약어지만 `\password user`처럼 그대로 쓰면 된다.

### Grafana 관리자 비밀번호

이 값도 처음 만들 때만 적용된다. 로그인한 뒤 프로필 → Change password에서 바꾸고 `.env`에도 같은 값을 적는다. 로그인할 수 없으면 아래 명령을 실행하고 새 값을 입력한 뒤 Enter, Ctrl+D를 누른다.

```bash
docker exec -i polyglot-shop-grafana-1 grafana cli admin reset-admin-password --password-from-stdin
```

### Discord 웹훅

Discord 채널 설정 → 연동 → 웹후크에서 새로 만들고, `.env`의 `DISCORD_WEBHOOK_URL`을 바꾼 뒤 `deploy.sh apply`를 실행한다. 확인이 끝나면 이전 웹훅을 지운다.
