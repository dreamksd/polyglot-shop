"""recommendation은 상품 추천 gRPC 서비스다.

`python3 -m recommendation healthcheck`는 실행 중인 서비스의 상태를 확인해 종료 코드로 알린다.
"""

import os
import signal
import sys


def port() -> int:
    raw = os.environ.get("PORT") or "50051"
    if not (raw.isascii() and raw.isdigit() and 1 <= int(raw) <= 65535):
        raise ValueError("PORT는 1에서 65535 사이의 정수여야 합니다")
    return int(raw)


async def serve() -> None:
    import asyncio
    import random

    from . import app

    stopping = asyncio.Event()
    for signum in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(signum, stopping.set)
    catalog_addr = os.environ.get("CATALOG_ADDR")
    if not catalog_addr:
        raise ValueError("CATALOG_ADDR이 없습니다")
    service = await app.start(catalog_addr, port(), os.environ.get("SERVICE_VERSION") or "dev", random.Random())
    await stopping.wait()
    await service.stop()


def main() -> int:
    if sys.argv[1:] == ["healthcheck"]:
        # 서비스와 같은 컨테이너의 메모리를 쓰며 자주 실행되므로 다른 모듈을 불러오지 않는다.
        from .healthcheck import healthcheck

        return 0 if healthcheck(port()) else 1

    # 모듈을 불러오는 동안 받은 SIGTERM에도 바로 끝난다. PID 1은 처리기가 없으면 신호를 무시한다.
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    # gRPC 내부 로그는 JSON이 아니다. 필요한 오류는 호출 결과로 받아 직접 남긴다.
    os.environ.setdefault("GRPC_VERBOSITY", "NONE")
    import asyncio

    from . import log

    log.setup(sys.stdout)
    try:
        asyncio.run(serve())
    except Exception as e:
        log.error("서비스 종료", error=log.describe(e))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
