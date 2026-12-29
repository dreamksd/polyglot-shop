import asyncio
import os
import time
from unittest import mock

import grpc
from grpc import StatusCode
from opentelemetry.proto.collector.metrics.v1 import metrics_service_pb2, metrics_service_pb2_grpc
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2, trace_service_pb2_grpc

from .helpers import ServiceTestCase, product

SERVER, CLIENT = 2, 3
METHOD = "shop.recommendation.v1.RecommendationService/ListRecommendations"
CATALOG_METHOD = "shop.catalog.v1.ProductCatalogService/ListProducts"
TRACE_ID = "0af7651916cd43dd8448eb211c80319c"
PARENT = {"metadata": (("traceparent", f"00-{TRACE_ID}-b7ad6b7169203331-01"),)}


class Collector(trace_service_pb2_grpc.TraceServiceServicer, metrics_service_pb2_grpc.MetricsServiceServicer):
    """받은 내용을 기억하는 가짜 OTLP 수집기."""

    def __init__(self):
        self.resources, self.spans, self.metrics = [], [], {}

    async def Export(self, request, context):
        if isinstance(request, trace_service_pb2.ExportTraceServiceRequest):
            for r in request.resource_spans:
                self.resources.append({a.key: a.value.string_value for a in r.resource.attributes})
                self.spans += [s for scope in r.scope_spans for s in scope.spans]
            return trace_service_pb2.ExportTraceServiceResponse()
        for r in request.resource_metrics:
            self.metrics |= {m.name: m for scope in r.scope_metrics for m in scope.metrics}
        return metrics_service_pb2.ExportMetricsServiceResponse()


class Telemetry(ServiceTestCase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.catalog.products = [product("a"), product("b")]

    def environment(self, **values):
        patch = mock.patch.dict(os.environ, values)
        patch.start()
        self.addCleanup(patch.stop)

    async def test_추적이_이어지고_지표_이름과_속성이_다른_서비스와_같다(self):
        collector = Collector()
        server = grpc.aio.server()
        trace_service_pb2_grpc.add_TraceServiceServicer_to_server(collector, server)
        metrics_service_pb2_grpc.add_MetricsServiceServicer_to_server(collector, server)
        port = server.add_insecure_port("127.0.0.1:0")
        await server.start()
        self.addAsyncCleanup(server.stop, None)
        self.environment(OTEL_EXPORTER_OTLP_ENDPOINT=f"http://127.0.0.1:{port}", OTEL_SERVICE_NAME="recommendation")

        service = await self.start()
        await self.recommend(**PARENT)
        await self.assert_serving()
        await self.assert_fails(StatusCode.INVALID_ARGUMENT, self.recommend(limit=13))
        self.catalog.error = StatusCode.INTERNAL
        await self.assert_fails(StatusCode.UNAVAILABLE, self.recommend())
        await service.stop()

        linked = [s for s in collector.spans if s.trace_id.hex() == TRACE_ID]
        [inbound] = [s for s in linked if s.kind == SERVER]
        [outbound] = [s for s in linked if s.kind == CLIENT]
        self.assertEqual((inbound.name, inbound.parent_span_id.hex()), (METHOD, "b7ad6b7169203331"))
        self.assertEqual((outbound.name, outbound.parent_span_id), (CATALOG_METHOD, inbound.span_id))
        # productcatalog이 받는 부모는 이 서비스의 호출 span이다.
        self.assertEqual(self.catalog.calls[0][3]["traceparent"], f"00-{TRACE_ID}-{outbound.span_id.hex()}-01")
        self.assertFalse([s.name for s in collector.spans if "Health" in s.name])
        # 상대의 오류 문구는 추적에 남기지 않는다.
        self.assertNotIn("secret-db", str(collector.spans))
        failed = {s.name for s in collector.spans if s.status.code == 2}
        self.assertEqual(failed, {METHOD, CATALOG_METHOD})
        self.assertEqual(collector.resources[0]["service.name"], "recommendation")
        self.assertEqual(collector.resources[0]["service.version"], "test-sha")

        def points(name):
            metric = collector.metrics[name]
            self.assertEqual(metric.unit, "s")
            result = {}
            for p in metric.histogram.data_points:
                self.assertEqual(p.explicit_bounds[0], 0.005)
                a = {a.key: a.value.string_value for a in p.attributes}
                self.assertEqual(a.pop("rpc.system.name"), "grpc")
                result[a.pop("rpc.method"), a.pop("rpc.status_code")] = p.count
                self.assertEqual(a, {})
            return result

        self.assertEqual(
            points("rpc.server.call.duration"),
            {(METHOD, "OK"): 1, (METHOD, "INVALID_ARGUMENT"): 1, (METHOD, "UNAVAILABLE"): 1},
        )
        self.assertEqual(points("rpc.client.call.duration"), {(CATALOG_METHOD, "OK"): 1, (CATALOG_METHOD, "INTERNAL"): 1})

        [line] = [l for l in self.log_lines() if l.get("trace_id") == TRACE_ID]
        self.assertEqual(line["span_id"], inbound.span_id.hex())
        self.assertEqual((line["level"], line["service"], line["method"], line["code"]), ("INFO", "recommendation", METHOD, "OK"))

    async def test_수집기가_멈춰_있어도_동작하고_제때_종료한다(self):
        self.environment(OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:1")
        service = await self.start()
        self.assertEqual(len(await self.recommend()), 2)
        begin = time.monotonic()
        await service.stop()
        self.assertLess(time.monotonic() - begin, 5)

    async def test_수집기_주소가_없어도_추적은_이어진다(self):
        await self.start()
        await self.recommend(**PARENT)
        self.assertIn(TRACE_ID, self.catalog.calls[0][3]["traceparent"])

    async def test_호출자가_떠난_요청은_CANCELLED로_남는다(self):
        await self.start()
        self.catalog.delay = 0.3
        call = asyncio.create_task(self.recommend())
        await asyncio.sleep(0.1)
        call.cancel()

        async def cancelled():
            self.assertEqual([(l["level"], l["code"]) for l in self.log_lines() if "code" in l], [("INFO", "CANCELLED")])

        await self.eventually(cancelled, seconds=2)
