"""test.sh가 쓰는 가짜 상품 서비스. 조회 상한인 상품 500개를 실제와 비슷한 크기로 준다."""

import asyncio
import signal

from .helpers import FakeCatalog, product


async def main():
    products = [product(f"product-{n:03}", f"분류 {n % 10}") for n in range(500)]
    for p in products:
        p.description = "매일 쓰기 좋은 깔끔한 상품입니다. 선물하기에도 알맞습니다. " * 3
    catalog = FakeCatalog(products)
    catalog.port = 50051
    await catalog.start("0.0.0.0")
    stopped = asyncio.Event()
    asyncio.get_running_loop().add_signal_handler(signal.SIGTERM, stopped.set)
    await stopped.wait()


asyncio.run(main())
