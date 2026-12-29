"""보고 있거나 담은 상품을 뺀 추천. 같은 분류의 상품이 먼저 나온다."""

import random

from grpc import StatusCode
from shop.recommendation.v1 import recommendation_pb2

from . import log
from .catalog import Catalog, CatalogUnavailable
from .rpc import RpcError

_DEFAULT_LIMIT = 4
_MAX_LIMIT = 12
_MAX_IDS = 100
_MAX_ID_BYTES = 100


class Recommender:
    def __init__(self, catalog: Catalog, rng: random.Random):
        self._catalog, self._rng = catalog, rng

    async def list(
        self, request: recommendation_pb2.ListRecommendationsRequest, timeout: float | None
    ) -> recommendation_pb2.ListRecommendationsResponse:
        if not 0 <= request.limit <= _MAX_LIMIT:
            raise RpcError(StatusCode.INVALID_ARGUMENT, f"limit은 0에서 {_MAX_LIMIT} 사이여야 합니다")
        if len(request.product_ids) > _MAX_IDS:
            raise RpcError(StatusCode.INVALID_ARGUMENT, f"상품은 {_MAX_IDS}개까지 보낼 수 있습니다")
        if not all(1 <= len(id.encode()) <= _MAX_ID_BYTES for id in request.product_ids):
            raise RpcError(StatusCode.INVALID_ARGUMENT, "상품 id가 올바르지 않습니다")

        try:
            products = await self._catalog.products(timeout)
        except CatalogUnavailable as e:
            log.error("상품 서비스를 사용할 수 없음", error=str(e))
            raise RpcError(StatusCode.UNAVAILABLE, "추천 상품을 잠시 불러올 수 없습니다") from e

        excluded = set(request.product_ids)
        categories = {p.category for p in products if p.id in excluded}
        same, others = [], []
        for p in products:
            if p.id not in excluded:
                (same if p.category in categories else others).append(p)
        self._rng.shuffle(same)
        self._rng.shuffle(others)
        limit = request.limit or _DEFAULT_LIMIT
        return recommendation_pb2.ListRecommendationsResponse(products=(same + others)[:limit])
