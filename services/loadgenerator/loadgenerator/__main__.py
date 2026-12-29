"""loadgenerator는 정해진 시간 동안 쇼핑몰을 이용하고 결과를 한 줄 JSON으로 남긴 뒤 끝난다.

종료 코드: 0 정상, 1 실패율이 1%를 넘거나 요청이 없음, 2 잘못된 설정
"""

import os
import signal
import sys


def main() -> int:
    from . import config, log

    log.setup(sys.stdout)

    def leave(*_) -> None:
        log.warn("시작하기 전에 중단됨")
        os._exit(1)

    # 모듈을 불러오는 데 몇 초가 걸릴 수 있다. 아직 만든 데이터가 없으므로 그동안 받은 SIGTERM에는 바로 끝난다.
    # PID 1은 처리기가 없으면 신호를 무시한다.
    signals = (signal.SIGTERM, signal.SIGINT)
    for signum in signals:
        signal.signal(signum, leave)

    try:
        settings = config.load(os.environ)
    except ValueError as e:
        log.error("설정이 올바르지 않음", error=str(e))
        return 2

    import locust  # noqa: F401 - 표준 라이브러리를 gevent용으로 바꾸므로 다른 모듈보다 먼저 부른다.
    import gevent
    from gevent.event import Event

    from . import run

    stopping = Event()
    for signum in signals:
        gevent.signal_handler(signum, stopping.set)

    version = os.environ.get("SERVICE_VERSION") or "dev"
    log.info(
        "가상 트래픽 시작", version=version, run_id=settings.run_id, target=settings.target_url,
        users=settings.users, members=settings.members, duration_seconds=settings.duration_seconds,
    )
    result = run.run(settings, stopping, version)
    code = run.exit_code(result)
    (log.error if code else log.info)("가상 트래픽 결과", **result)
    return code


if __name__ == "__main__":
    code = main()
    sys.stdout.flush()
    # 라이브러리의 스레드가 매달린 이름 조회를 기다리느라 늦게 끝나지 않게 바로 끝낸다.
    os._exit(code)
