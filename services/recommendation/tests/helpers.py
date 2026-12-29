"""테스트 도구: 가짜 상품 서비스와, 같은 프로세스에서 띄우는 추천 서비스."""

import asyncio
import io
import json
import logging
import random
import time
import unittest

import grpc
from grpc_health.v1 import health_pb2, health_pb2_grpc
from shop.catalog.v1 import catalog_pb2, catalog_pb2_grpc
from shop.recommendation.v1 import recommendation_pb2, recommendation_pb2_grpc

from recommendation import app, log


def product(id, category="주방", price=1000):
    return catalog_pb2.Product(id=id, name=f"상품 {id}", description="설명", price_krw=price, image_path=f"/{id}.svg", category=category)


class FakeCatalog(catalog_pb2_grpc.ProductCatalogServiceServicer):
    """실제 서비스와 같은 제한과 순서로 답한다. 멈췄다가 같은 포트로 다시 뜰 수 있다."""

    def __init__(self, products=()):
        self.products = list(products)
        self.port = 0
        self.calls = []  # 요청마다 (limit, offset, 남은 시간, 메타데이터)
        self.delay = 0
        self.error = None
        self.on_page = lambda offset: None

    async def ListProducts(self, request, context):
        self.calls.append((request.limit, request.offset, context.time_remaining(), dict(context.invocation_metadata())))
        await asyncio.sleep(self.delay)
        if self.error:
            await context.abort(self.error, "secret-db.internal:5432 접속 실패")
        if not 0 <= request.limit <= 100 or request.offset < 0:
            await context.abort(grpc.StatusCode.INVALID_ARGUMENT, "범위를 벗어남")
        products = sorted(self.products, key=lambda p: p.id)
        page = products[request.offset : request.offset + (request.limit or 20)]
        self.on_page(request.offset)
        return catalog_pb2.ListProductsResponse(products=page, total=len(products))

    async def start(self, host="127.0.0.1"):
        self.server = grpc.aio.server(options=[("grpc.so_reuseport", 0)])
        catalog_pb2_grpc.add_ProductCatalogServiceServicer_to_server(self, self.server)
        self.port = self.server.add_insecure_port(f"{host}:{self.port}")
        await self.server.start()

    async def stop(self):
        await self.server.stop(None)


class ServiceTestCase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.logs = io.StringIO()
        log.setup(self.logs)
        self.addCleanup(logging.getLogger().handlers.clear)
        self.catalog = FakeCatalog()
        await self.catalog.start()
        self.addAsyncCleanup(self.catalog.stop)

    async def start(self, catalog_addr=None, seed=1):
        service = await app.start(catalog_addr or f"127.0.0.1:{self.catalog.port}", port=0, version="test-sha", rng=random.Random(seed))
        self.addAsyncCleanup(service.stop)
        channel = grpc.aio.insecure_channel(f"127.0.0.1:{service.port}")
        self.addAsyncCleanup(channel.close)
        self.stub = recommendation_pb2_grpc.RecommendationServiceStub(channel)
        self.health = health_pb2_grpc.HealthStub(channel)
        return service

    async def recommend(self, *ids, limit=0, timeout=5, metadata=None):
        request = recommendation_pb2.ListRecommendationsRequest(product_ids=ids, limit=limit)
        return list((await self.stub.ListRecommendations(request, timeout=timeout, metadata=metadata)).products)

    async def recommend_ids(self, *ids, **options):
        return [p.id for p in await self.recommend(*ids, **options)]

    async def assert_fails(self, code, call, within=1.0):
        begin = time.monotonic()
        with self.assertRaises(grpc.aio.AioRpcError) as caught:
            await call
        self.assertLess(time.monotonic() - begin, within)
        self.assertEqual(caught.exception.code(), code)
        return caught.exception.details()

    async def assert_serving(self):
        for name in ("", "shop.recommendation.v1.RecommendationService"):
            reply = await self.health.Check(health_pb2.HealthCheckRequest(service=name), timeout=1)
            self.assertEqual(reply.status, health_pb2.HealthCheckResponse.SERVING)

    async def eventually(self, call, seconds=5):
        """call이 성공할 때까지 되풀이하고 결과를 돌려준다."""
        deadline = time.monotonic() + seconds
        while True:
            try:
                return await call()
            except (grpc.aio.AioRpcError, AssertionError):
                if time.monotonic() > deadline:
                    raise
                await asyncio.sleep(0.1)

    def log_lines(self):
        return [json.loads(line) for line in self.logs.getvalue().splitlines()]
