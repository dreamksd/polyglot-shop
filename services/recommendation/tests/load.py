"""test.sh가 런타임 이미지에 부하를 줄 때 쓴다: python -m tests.load <주소> <동시 요청> <반복> [overload]

모두 1초 안에 끝나고 95% 넘게 성공해야 한다. overload면 처리량을 넘겨 보내는 것이므로, frontend처럼 500ms만 기다리고 실패도 받아들인다.
"""

import asyncio
import collections
import sys
import time

import grpc
from shop.recommendation.v1 import recommendation_pb2, recommendation_pb2_grpc


async def main(address, concurrent, rounds, overload):
    results, seconds = collections.Counter(), []
    async with grpc.aio.insecure_channel(address) as channel:
        stub = recommendation_pb2_grpc.RecommendationServiceStub(channel)

        async def visitor(n):
            ids = [f"product-{(n + i) % 500:03}" for i in range(100)]
            for _ in range(rounds):
                begin = time.monotonic()
                try:
                    reply = await stub.ListRecommendations(
                        recommendation_pb2.ListRecommendationsRequest(product_ids=ids, limit=12), timeout=0.5 if overload else 5
                    )
                    assert len(reply.products) == 12 and not {p.id for p in reply.products} & set(ids)
                    results["OK"] += 1
                except grpc.aio.AioRpcError as e:
                    results[e.code().name] += 1
                seconds.append(time.monotonic() - begin)

        await asyncio.gather(*(visitor(n) for n in range(concurrent)))
    seconds.sort()
    print(f"동시 {concurrent}: {dict(results)}, p50 {seconds[len(seconds) // 2] * 1000:.0f}ms, 최대 {seconds[-1] * 1000:.0f}ms")
    if overload:
        assert set(results) <= {"OK", "UNAVAILABLE", "DEADLINE_EXCEEDED"}, "예상하지 못한 결과"
        return
    assert seconds[-1] < 1, "1초를 넘김"
    assert set(results) <= {"OK", "UNAVAILABLE"} and results["OK"] > 0.95 * len(seconds), "실패가 많음"


asyncio.run(main(sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4:] == ["overload"]))
