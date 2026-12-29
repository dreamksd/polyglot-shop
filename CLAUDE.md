# polyglot-shop

여러 언어로 만든 마이크로서비스 쇼핑몰. 설계는 `docs/superpowers/specs/`에 있다.

## 팀장(메인 세션)의 진행 방식
- 사용자는 서비스마다 별도 에이전트가 작업하기를 원한다. `dashboard/plan.json`의 담당 에이전트에게 작업을 맡긴다.
- `python3 dashboard/board.py list`로 선행 작업이 끝난 것을 골라 작업 ID, 구현 계획 위치, 완료 조건을 전달한다.
- 메모리가 7GB이므로 동시에 최대 2개 에이전트만 실행한다.
- 결과와 테스트를 직접 확인한 뒤 `board.py approve <ID>`, 문제가 있으면 `board.py reject <ID> --note "이유"`를 쓴다.
- `protos/`, 설계, 구현 계획, `dashboard/plan.json`은 팀장이 관리한다.
- 설계를 사용자가 승인하기 전에는 쇼핑몰 구현을 시작하지 않는다.

## 대시보드
`python3 dashboard/server.py` 실행 후 http://127.0.0.1:8090
같은 네트워크의 다른 기기에서도 보려면 `DASHBOARD_HOST=0.0.0.0`을 붙여 실행한다. 로그인이 없으니 믿을 수 있는 내부망에서만 쓴다.
운영 컴퓨터에서는 systemd 사용자 서비스 `polyglot-shop-dashboard`가 부팅할 때 켠다. 직접 실행하지 말고 `systemctl --user status|restart polyglot-shop-dashboard`를 쓴다.
