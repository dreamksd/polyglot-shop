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

공개로 바꾼 패키지는 다시 비공개로 바꿀 수 없다. 새 서비스를 추가할 때도 같은 일을 한다.

### 3. 서버

Docker(Compose 포함), git, curl이 있고 `docker` 명령을 쓸 수 있는 일반 사용자로 실행한다.

```bash
git clone https://github.com/dreamksd/polyglot-shop.git && cd polyglot-shop
deploy/server/install.sh
sudo loginctl enable-linger "$USER"   # install.sh가 안내할 때만. 로그아웃해도 자동 배포가 돌게 한다.
```

`install.sh`는 무작위 비밀번호로 `.env`를 만들고 타이머를 켠다. 다시 실행해도 `.env`와 배포 기록은 바뀌지 않는다. **`deploy/server/`의 파일이 바뀌면 서버에서 `git pull` 후 `install.sh`를 다시 실행해야 반영된다.** 나머지 설정은 자동 배포에 포함된다.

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

DB는 되돌리지 않는다. 그래서 DB 변경은 직전 버전 코드에서도 동작하게 작성해야 한다.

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

## 장바구니 저장소(Redis)

장바구니는 `redis-data` 볼륨에 남아 재시작과 배포 뒤에도 유지된다. 1초마다 디스크에 쓰므로 서버가 갑자기 꺼지면 마지막 1초의 변경은 사라질 수 있다. 비밀번호가 없는 대신 내부 네트워크 `cart-data`에 두어 cart와 Alloy만 접속한다. 이 네트워크에 다른 서비스를 넣거나 포트를 열지 않는다.

```bash
docker exec polyglot-shop-redis-1 redis-cli info memory     # used_memory가 maxmemory(48MB)에 가까운지
docker exec polyglot-shop-redis-1 redis-cli info stats      # evicted_keys: 메모리가 차서 지운 비회원 장바구니 수
```

메모리가 차면 만료가 가까운 비회원 장바구니부터 지운다. 회원 장바구니와 주문 처리 기록(`cart:orders:<회원 ID>`, 주문한 회원마다 하나)은 지우지 않으므로, 이것만으로 가득 차면 담기가 503으로 실패한다. 그때는 `deploy/compose.yaml`에서 redis의 `--maxmemory`와 `mem_limit`를 함께 늘린다. 디스크에 다시 쓰는 동안 메모리를 더 쓰므로 `mem_limit`는 `--maxmemory`의 두 배 이상으로 둔다.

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
