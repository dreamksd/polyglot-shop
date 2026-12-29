"""productcatalog 조회."""

import asyncio
import time

import grpc
from shop.catalog.v1 import catalog_pb2, catalog_pb2_grpc

from .rpc import Rpc

_METHOD = "shop.catalog.v1.ProductCatalogService/ListProducts"
_PAGE_SIZE = 100
_MAX_PAGES = 5
_TIMEOUT_SECONDS = 0.4  # 모든 쪽을 합친 제한
_RECONNECT_SECONDS = 1


class CatalogUnavailable(Exception):
    pass


class Catalog:
    def __init__(self, address: str, rpc: Rpc):
        self._address, self._rpc = address, rpc
        self._closing: set[asyncio.Task] = set()
        self._connect()

    def _connect(self) -> None:
        # 채널끼리 연결을 나눠 쓰지 않아야 새 채널이 새로 접속한다.
        self._channel = grpc.aio.insecure_channel(self._address, options=[("grpc.use_local_subchannel_pool", 1)])
        self._channel.get_state(try_to_connect=True)
        self._connected_at = time.monotonic()
        self._list = catalog_pb2_grpc.ProductCatalogServiceStub(self._channel).ListProducts

    def _reconnect(self) -> None:
        """실패한 채널을 새것으로 바꾼다.

        gRPC는 접속과 주소 조회에 실패할수록 다음 시도를 최대 2분까지 미루고, 상대가 말없이 사라진 연결은
        오래 붙들고 있다. 새 채널은 바로 다시 접속하므로 상품 서비스가 돌아오면 곧 회복한다.
        """
        if time.monotonic() - self._connected_at < _RECONNECT_SECONDS:
            return
        task = asyncio.create_task(self._close_later(self._channel))
        self._closing.add(task)
        task.add_done_callback(self._closing.discard)
        self._connect()

    @staticmethod
    async def _close_later(channel: grpc.aio.Channel) -> None:
        try:
            await asyncio.sleep(2 * _TIMEOUT_SECONDS)  # 이 채널로 보낸 다른 요청이 끝날 시간
        finally:
            await channel.close()

    async def products(self, timeout: float | None) -> list[catalog_pb2.Product]:
        """모든 상품. timeout은 호출자의 남은 시간(초)이고, 없으면 None이다."""
        limit = _TIMEOUT_SECONDS if timeout is None else min(timeout, _TIMEOUT_SECONDS)
        deadline = time.monotonic() + limit
        # 쪽을 넘기는 사이 상품이 바뀌면 같은 상품이 두 번 올 수 있다.
        found: dict[str, catalog_pb2.Product] = {}
        for page in range(_MAX_PAGES):
            offset = page * _PAGE_SIZE
            request = catalog_pb2.ListProductsRequest(limit=_PAGE_SIZE, offset=offset)
            try:
                reply = await self._rpc.call(_METHOD, self._list, request, max(deadline - time.monotonic(), 0))
            except grpc.aio.AioRpcError as e:
                if e.code() in (grpc.StatusCode.UNAVAILABLE, grpc.StatusCode.DEADLINE_EXCEEDED):
                    self._reconnect()
                raise CatalogUnavailable(f"{e.code().name}: {e.details()}") from e
            found.update((p.id, p) for p in reply.products)
            if offset + _PAGE_SIZE >= reply.total:
                break
        return list(found.values())

    async def close(self) -> None:
        for task in self._closing:
            task.cancel()
        await asyncio.gather(*self._closing, return_exceptions=True)
        await self._channel.close()
