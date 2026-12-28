package shop.order;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static shop.order.Shop.fails;
import static shop.order.Shop.id;
import static shop.order.Shop.within;

import com.google.protobuf.ByteString;
import com.google.protobuf.MessageLite;
import io.grpc.Metadata;
import io.grpc.MethodDescriptor;
import io.grpc.Server;
import io.grpc.ServerServiceDefinition;
import io.grpc.Status.Code;
import io.grpc.netty.shaded.io.grpc.netty.NettyServerBuilder;
import io.grpc.protobuf.lite.ProtoLiteUtils;
import io.grpc.stub.ServerCalls;
import java.io.IOException;
import java.time.Duration;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.Queue;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.stream.Collectors;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import shop.order.otlp.MetricsRequest;
import shop.order.otlp.Span;
import shop.order.otlp.TraceRequest;

class TelemetryTest {
    private static final int SERVER = 2, CLIENT = 3;

    /** 받은 내용을 기억하는 가짜 OTLP 수집기 */
    private static final class Collector implements AutoCloseable {
        final Queue<TraceRequest> traces = new ConcurrentLinkedQueue<>();
        final Queue<MetricsRequest> metrics = new ConcurrentLinkedQueue<>();
        private final Server server;

        Collector() throws IOException {
            server = NettyServerBuilder.forPort(0)
                    .addService(accept("trace.v1.TraceService", TraceRequest.getDefaultInstance(), traces))
                    .addService(accept("metrics.v1.MetricsService", MetricsRequest.getDefaultInstance(), metrics))
                    .build().start();
        }

        private static <T extends MessageLite> ServerServiceDefinition accept(String name, T type, Queue<T> into) {
            var service = "opentelemetry.proto.collector." + name;
            var method = MethodDescriptor.<T, TraceRequest>newBuilder()
                    .setType(MethodDescriptor.MethodType.UNARY)
                    .setFullMethodName(service + "/Export")
                    .setRequestMarshaller(ProtoLiteUtils.marshaller(type))
                    .setResponseMarshaller(ProtoLiteUtils.marshaller(TraceRequest.getDefaultInstance()))
                    .build();
            return ServerServiceDefinition.builder(service).addMethod(method, ServerCalls.asyncUnaryCall((request, reply) -> {
                into.add(request);
                reply.onNext(TraceRequest.getDefaultInstance());
                reply.onCompleted();
            })).build();
        }

        Map<String, String> env() {
            return Map.of("OTEL_EXPORTER_OTLP_ENDPOINT", "http://127.0.0.1:" + server.getPort(), "OTEL_METRIC_EXPORT_INTERVAL", "15000");
        }

        @Override
        public void close() {
            server.shutdownNow();
        }
    }

    private static String hex(ByteString bytes) {
        return HexFormat.of().formatHex(bytes.toByteArray());
    }

    @Test
    @DisplayName("한 요청의 추적이 cart, catalog, DB까지 이어지고 지표와 로그의 이름이 다른 서비스와 같다")
    void exports() throws Exception {
        var traceId = "0af7651916cd43dd8448eb211c80319c";
        try (var collector = new Collector()) {
            String userId = id();
            List<String> logs;
            try (var shop = new Shop(Duration.ofHours(1), collector.env())) {
                shop.cart.add(userId, "mug", 1);
                var headers = new Metadata();
                headers.put(Metadata.Key.of("traceparent", Metadata.ASCII_STRING_MARSHALLER), "00-" + traceId + "-b7ad6b7169203331-01");
                var key = id();
                shop.orderWith(headers, userId, key, 12_000);
                shop.order(userId, key, 12_000);
                fails(Code.FAILED_PRECONDITION, () -> shop.order(userId, id(), 12_000));
                shop.cart.get = FakeCart.Mode.FAIL;
                fails(Code.UNAVAILABLE, () -> shop.order(userId, id(), 12_000));
                shop.stopApp(); // 남은 것을 모두 보낸다.
                logs = List.copyOf(shop.logs);
            }

            var spans = collector.traces.stream().flatMap(t -> t.getResourceSpansList().stream())
                    .flatMap(r -> r.getScopeSpansList().stream()).flatMap(s -> s.getSpansList().stream()).toList();
            assertTrue(spans.stream().noneMatch(s -> s.getName().contains("Health") || s.getName().contains("SELECT 1")));
            var linked = spans.stream().filter(s -> hex(s.getTraceId()).equals(traceId)).toList();
            var server = linked.stream().filter(s -> s.getKind() == SERVER).findFirst().orElseThrow();
            assertEquals("shop.order.v1.OrderService/CreateOrder", server.getName());
            assertEquals("b7ad6b7169203331", hex(server.getParentSpanId()));
            var children = linked.stream().filter(s -> s.getKind() == CLIENT).toList();
            assertTrue(children.stream().allMatch(s -> s.getParentSpanId().equals(server.getSpanId())));
            var names = children.stream().map(Span::getName).collect(Collectors.toSet());
            assertTrue(names.containsAll(List.of("shop.cart.v1.CartService/GetCart", "shop.catalog.v1.ProductCatalogService/BatchGetProducts",
                    "shop.cart.v1.CartService/RemoveOrderedItems", "SELECT orders", "INSERT orders, order_items", "COMMIT")), names.toString());

            var raw = collector.traces.stream().map(TraceRequest::toByteString).map(ByteString::toStringUtf8).collect(Collectors.joining());
            assertTrue(raw.contains("db.query.text") && raw.contains("INSERT INTO orders"));
            assertTrue(!raw.contains(userId), "쿼리 매개변수가 추적에 있음");

            var resource = collector.traces.peek().getResourceSpans(0).getResource().getAttributesList().stream()
                    .collect(Collectors.toMap(a -> a.getKey(), a -> a.getValue().getStringValue()));
            assertEquals("order", resource.get("service.name"));
            assertEquals("test-sha", resource.get("service.version"));

            var metrics = collector.metrics.stream().flatMap(m -> m.getResourceMetricsList().stream())
                    .flatMap(r -> r.getScopeMetricsList().stream()).flatMap(s -> s.getMetricsList().stream()).toList();
            var metricNames = metrics.stream().map(m -> m.getName()).collect(Collectors.toSet());
            assertTrue(metricNames.containsAll(List.of("rpc.server.call.duration", "rpc.client.call.duration", "db.client.operation.duration")), metricNames.toString());
            var counts = metrics.stream().filter(m -> m.getName().equals("shop.orders")).toList().getLast().getSum().getDataPointsList().stream()
                    .collect(Collectors.toMap(p -> p.getAttributes(0).getValue().getStringValue(), p -> p.getAsInt()));
            assertEquals(Map.of("created", 1L, "replayed", 1L, "rejected", 1L, "failed", 1L), counts);

            var request = logs.stream().filter(l -> l.contains(traceId) && l.contains("요청 처리")).findFirst().orElseThrow();
            assertTrue(request.contains(hex(server.getSpanId())) && request.contains("\"code\":\"OK\""), request);
        }
    }

    @Test
    @DisplayName("수집기가 멈춰 있어도 동작하고 제때 종료한다")
    void collectorDown() throws Exception {
        try (var shop = new Shop(Duration.ofHours(1), Map.of("OTEL_EXPORTER_OTLP_ENDPOINT", "http://127.0.0.1:1"))) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            shop.order(user, id(), 12_000);
            within(6000, shop::stopApp);
        }
    }
}
