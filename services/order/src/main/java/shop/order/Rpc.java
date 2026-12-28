package shop.order;

import io.grpc.CallOptions;
import io.grpc.Channel;
import io.grpc.ClientCall;
import io.grpc.ClientInterceptor;
import io.grpc.ForwardingClientCall.SimpleForwardingClientCall;
import io.grpc.ForwardingClientCallListener.SimpleForwardingClientCallListener;
import io.grpc.ForwardingServerCall.SimpleForwardingServerCall;
import io.grpc.ForwardingServerCallListener.SimpleForwardingServerCallListener;
import io.grpc.Metadata;
import io.grpc.MethodDescriptor;
import io.grpc.ServerCall;
import io.grpc.ServerCallHandler;
import io.grpc.ServerInterceptor;
import io.grpc.Status;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.metrics.DoubleHistogram;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.propagation.TextMapGetter;
import java.util.EnumSet;
import java.util.List;
import java.util.Set;

/** gRPC 서버와 클라이언트의 추적, 지표, 로그. 메서드와 결과 코드만 남기고 요청 내용은 남기지 않는다. */
final class Rpc {
    private static final AttributeKey<String> SYSTEM = AttributeKey.stringKey("rpc.system.name");
    private static final AttributeKey<String> METHOD = AttributeKey.stringKey("rpc.method");
    private static final AttributeKey<String> CODE = AttributeKey.stringKey("rpc.status_code");
    private static final List<Double> SECONDS =
            List.of(0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1.0, 2.5, 5.0, 7.5, 10.0);
    private static final Set<Status.Code> SERVER_ERRORS =
            EnumSet.of(Status.Code.UNKNOWN, Status.Code.INTERNAL, Status.Code.UNAVAILABLE);
    private static final TextMapGetter<Metadata> HEADERS = new TextMapGetter<>() {
        @Override
        public Iterable<String> keys(Metadata headers) {
            return headers.keys();
        }

        @Override
        public String get(Metadata headers, String name) {
            return headers == null ? null : headers.get(key(name));
        }
    };

    private Rpc() {}

    private static Metadata.Key<String> key(String name) {
        return Metadata.Key.of(name, Metadata.ASCII_STRING_MARSHALLER);
    }

    /** 요청 하나의 span과 걸린 시간 */
    private record Call(Span span, DoubleHistogram duration, String method, long begin) {
        static Call start(Telemetry telemetry, DoubleHistogram duration, String method, SpanKind kind, Context parent) {
            var span = telemetry.tracer.spanBuilder(method).setSpanKind(kind).setParent(parent)
                    .setAttribute(SYSTEM, "grpc").setAttribute(METHOD, method).startSpan();
            return new Call(span, duration, method, System.nanoTime());
        }

        /** 걸린 시간(초)을 돌려준다. */
        double end(Status.Code code, boolean failed) {
            double seconds = (System.nanoTime() - begin) / 1e9;
            duration.record(seconds, Attributes.of(SYSTEM, "grpc", METHOD, method, CODE, code.name()));
            span.setAttribute(CODE, code.name());
            if (failed) span.setStatus(StatusCode.ERROR);
            span.end();
            return seconds;
        }
    }

    static ServerInterceptor server(Telemetry telemetry, Log log) {
        var duration = telemetry.duration("rpc.server.call.duration", SECONDS);
        return new ServerInterceptor() {
            @Override
            public <Q, S> ServerCall.Listener<Q> interceptCall(ServerCall<Q, S> call, Metadata headers, ServerCallHandler<Q, S> next) {
                var parent = telemetry.propagator.extract(Context.root(), headers, HEADERS);
                var rpc = Call.start(telemetry, duration, call.getMethodDescriptor().getFullMethodName(), SpanKind.SERVER, parent);
                var context = parent.with(rpc.span());
                var sent = new Status.Code[] {Status.Code.UNKNOWN};
                var forwarding = new SimpleForwardingServerCall<Q, S>(call) {
                    @Override
                    public void close(Status status, Metadata trailers) {
                        sent[0] = status.getCode();
                        super.close(status, trailers);
                    }
                };
                try (var _ = context.makeCurrent()) {
                    return new SimpleForwardingServerCallListener<>(next.startCall(forwarding, headers)) {
                        @Override
                        public void onHalfClose() { // 요청 처리 함수가 여기서 실행된다.
                            try (var _ = context.makeCurrent()) {
                                super.onHalfClose();
                            }
                        }

                        @Override
                        public void onComplete() {
                            super.onComplete();
                            finish(sent[0]);
                        }

                        @Override
                        public void onCancel() { // 호출자가 먼저 떠나 결과가 전달되지 않았다.
                            super.onCancel();
                            finish(Status.Code.CANCELLED);
                        }

                        private void finish(Status.Code code) {
                            boolean failed = SERVER_ERRORS.contains(code);
                            double seconds = rpc.end(code, failed);
                            Object[] fields = {"method", rpc.method(), "code", code.name(), "duration_ms", Math.round(seconds * 1e6) / 1000.0};
                            try (var _ = context.makeCurrent()) {
                                if (failed) log.error("요청 처리", fields);
                                else log.info("요청 처리", fields);
                            }
                        }
                    };
                }
            }
        };
    }

    static ClientInterceptor client(Telemetry telemetry) {
        var duration = telemetry.duration("rpc.client.call.duration", SECONDS);
        return new ClientInterceptor() {
            @Override
            public <Q, S> ClientCall<Q, S> interceptCall(MethodDescriptor<Q, S> method, CallOptions options, Channel next) {
                var parent = Context.current();
                return new SimpleForwardingClientCall<>(next.newCall(method, options)) {
                    @Override
                    public void start(Listener<S> listener, Metadata headers) {
                        var rpc = Call.start(telemetry, duration, method.getFullMethodName(), SpanKind.CLIENT, parent);
                        telemetry.propagator.inject(parent.with(rpc.span()), headers, (h, name, value) -> h.put(key(name), value));
                        super.start(new SimpleForwardingClientCallListener<>(listener) {
                            @Override
                            public void onClose(Status status, Metadata trailers) {
                                rpc.end(status.getCode(), !status.isOk());
                                super.onClose(status, trailers);
                            }
                        }, headers);
                    }
                };
            }
        };
    }
}
