import asyncio
import time

import grpc
from grpc import StatusCode

from recommendation.healthcheck import healthcheck

from .helpers import ServiceTestCase, product


class Outage(ServiceTestCase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.catalog.products = [product("a"), product("b")]

    async def unavailable(self):
        details = await self.assert_fails(StatusCode.UNAVAILABLE, self.recommend())
        for secret in ("127.0.0.1", str(self.catalog.port), "secret-db", "internal"):
            self.assertNotIn(secret, details)

    async def test_상품_서비스가_꺼졌다_돌아오면_회복한다(self):
        await self.start()
        self.assertEqual(len(await self.recommend()), 2)
        await self.catalog.stop()
        begin = time.monotonic()
        while time.monotonic() - begin < 6:  # gRPC의 기본 재접속 간격이 3초를 넘게 길어질 만큼 멈춘다.
            await self.unavailable()
            await asyncio.sleep(0.2)
        await self.assert_serving()
        await self.catalog.start()
        self.assertEqual(len(await self.eventually(self.recommend, seconds=2)), 2)

    async def test_상품_서비스보다_먼저_떠도_된다(self):
        await self.catalog.stop()
        await self.start()
        await self.assert_serving()
        await self.unavailable()
        await self.catalog.start()
        await self.eventually(self.recommend, seconds=2)

    async def test_응답이_매달려도_제때_답하고_회복한다(self):
        await self.start()
        self.catalog.delay = 30
        await asyncio.gather(*(self.unavailable() for _ in range(5)))
        await self.assert_serving()
        self.catalog.delay = 0
        await self.eventually(self.recommend, seconds=2)

    async def test_접속만_되고_답이_없어도_제때_답하고_회복한다(self):
        silent = await asyncio.start_server(lambda r, w: None, "127.0.0.1", 0)
        port = silent.sockets[0].getsockname()[1]
        await self.start(f"127.0.0.1:{port}")
        for _ in range(4):
            await self.unavailable()
        silent.close()
        silent.close_clients()
        await self.catalog.stop()
        self.catalog.port = port
        await self.catalog.start()
        await self.eventually(self.recommend, seconds=2)

    async def test_제한_시간은_모든_쪽을_합쳐_400ms다(self):
        self.catalog.products = [product(f"p{n:03}") for n in range(500)]
        self.catalog.delay = 0.15
        await self.start()
        begin = time.monotonic()
        await self.unavailable()
        self.assertLess(time.monotonic() - begin, 0.7)
        remaining = [c[2] for c in self.catalog.calls]
        self.assertLessEqual(remaining[0], 0.41)
        self.assertLess(remaining[1], 0.3)

    async def test_호출한_쪽의_남은_시간이_더_짧으면_그것을_따른다(self):
        await self.start()
        await self.recommend()
        self.catalog.calls.clear()
        self.catalog.delay = 30
        await self.assert_fails(StatusCode.DEADLINE_EXCEEDED, self.recommend(timeout=0.15), within=0.35)
        # gRPC가 제한 시간을 반올림해 0.15초를 조금 넘을 수 있다. 자체 제한인 0.4초와 구분되면 된다.
        self.assertLess(self.catalog.calls[0][2], 0.2)

    async def test_상품_서비스의_오류는_내용을_숨기고_UNAVAILABLE이다(self):
        await self.start()
        for code in (StatusCode.UNAVAILABLE, StatusCode.INTERNAL, StatusCode.INVALID_ARGUMENT):
            self.catalog.error = code
            await self.unavailable()
        self.catalog.error = None
        await self.eventually(self.recommend, seconds=2)

    async def test_예상하지_못한_오류는_원인을_로그에만_남긴다(self):
        service = await self.start()

        async def broken(request, timeout):
            raise ValueError("internal detail")

        service.recommender.list = broken
        self.assertNotIn("detail", await self.assert_fails(StatusCode.INTERNAL, self.recommend()))
        self.assertTrue(any("internal detail" in line.get("error", "") for line in self.log_lines()))

    async def test_처리_중인_요청을_마치고_종료한다(self):
        service = await self.start()
        self.catalog.delay = 0.2
        pending = asyncio.create_task(self.recommend())
        await asyncio.sleep(0.1)
        await service.stop()
        self.assertEqual(len(await pending), 2)

    async def test_healthcheck(self):
        service = await self.start()
        self.assertTrue(await asyncio.to_thread(healthcheck, service.port))
        port = service.port
        await service.stop()
        self.assertFalse(await asyncio.to_thread(healthcheck, port))
        silent = await asyncio.start_server(lambda r, w: None, "127.0.0.1", 0)
        begin = time.monotonic()
        self.assertFalse(await asyncio.to_thread(healthcheck, silent.sockets[0].getsockname()[1]))
        self.assertLess(time.monotonic() - begin, 2.5)
        silent.close()
        silent.close_clients()

    async def test_healthcheck는_NOT_SERVING을_실패로_본다(self):
        from grpc_health.v1 import health, health_pb2, health_pb2_grpc

        server = grpc.aio.server()
        servicer = health.aio.HealthServicer()
        await servicer.set("", health_pb2.HealthCheckResponse.NOT_SERVING)
        health_pb2_grpc.add_HealthServicer_to_server(servicer, server)
        port = server.add_insecure_port("127.0.0.1:0")
        await server.start()
        self.assertFalse(await asyncio.to_thread(healthcheck, port))
        await server.stop(None)
