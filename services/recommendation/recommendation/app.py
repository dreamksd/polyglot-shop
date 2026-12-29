"""서비스를 조립하고 시작과 종료를 맡는다."""

import random

import grpc
from grpc_health.v1 import health, health_pb2, health_pb2_grpc
from shop.recommendation.v1 import recommendation_pb2_grpc

from . import log
from .catalog import Catalog
from .recommender import Recommender
from .rpc import Rpc
from .telemetry import Telemetry

SERVICE = "shop.recommendation.v1.RecommendationService"
# 추적·지표를 보내는 3초와 합쳐 종료 제한 10초보다 작아야 한다.
_DRAIN_SECONDS = 5
# 가장 큰 요청(100바이트 ID 100개)은 11KB가 안 된다.
_MAX_REQUEST_BYTES = 64 * 1024


class _Servicer(recommendation_pb2_grpc.RecommendationServiceServicer):
    def __init__(self, recommender: Recommender, rpc: Rpc):
        self.ListRecommendations = rpc.server(f"{SERVICE}/ListRecommendations", lambda r, timeout: recommender.list(r, timeout))


class Service:
    def __init__(self, catalog_addr: str, version: str, rng: random.Random):
        self._telemetry = Telemetry(version)
        rpc = Rpc(self._telemetry)
        self._catalog = Catalog(catalog_addr, rpc)
        self.recommender = Recommender(self._catalog, rng)
        self._server = grpc.aio.server(
            options=[("grpc.max_receive_message_length", _MAX_REQUEST_BYTES), ("grpc.so_reuseport", 0)]
        )
        recommendation_pb2_grpc.add_RecommendationServiceServicer_to_server(_Servicer(self.recommender, rpc), self._server)
        # 자기 상태만 알린다. 상품 서비스가 멈춰도 이 서비스를 재시작할 이유가 없다.
        self._health = health.aio.HealthServicer()
        health_pb2_grpc.add_HealthServicer_to_server(self._health, self._server)
        self._stopped = False
        self.port = 0

    async def start(self, port: int) -> None:
        self.port = self._server.add_insecure_port(f"0.0.0.0:{port}")
        await self._server.start()
        for name in ("", SERVICE):
            await self._health.set(name, health_pb2.HealthCheckResponse.SERVING)

    async def stop(self) -> None:
        if self._stopped:
            return
        self._stopped = True
        log.info("종료 시작")
        await self._health.enter_graceful_shutdown()
        await self._server.stop(_DRAIN_SECONDS)
        await self._catalog.close()
        await self._telemetry.shutdown()
        log.info("종료 완료")


async def start(catalog_addr: str, port: int, version: str, rng: random.Random) -> Service:
    service = Service(catalog_addr, version, rng)
    try:
        await service.start(port)
    except BaseException:
        await service.stop()
        raise
    log.info("서비스 시작", port=service.port, version=version)
    return service
