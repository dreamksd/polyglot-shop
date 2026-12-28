package shop.order;

import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.metrics.DoubleHistogram;
import io.opentelemetry.api.metrics.Meter;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator;
import io.opentelemetry.context.propagation.ContextPropagators;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.sdk.OpenTelemetrySdk;
import io.opentelemetry.sdk.autoconfigure.AutoConfiguredOpenTelemetrySdk;
import java.time.Duration;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.TimeUnit;

/**
 * 표준 OTEL_* 환경 변수로 추적과 지표를 켠다. OTEL_EXPORTER_OTLP_ENDPOINT가 없으면 아무것도 내보내지 않는다.
 *
 * <p>자동 계측은 쓰지 않는다. 무엇을 기록하는지 Rpc와 Database에서 모두 볼 수 있고, 이름도 다른 서비스와 맞출 수 있다.
 */
final class Telemetry {
    static final String SERVICE_NAME = "order";
    private static final String SCOPE = "polyglot-shop/order";

    final Tracer tracer;
    final Meter meter;
    final TextMapPropagator propagator;
    private final OpenTelemetry otel;

    private Telemetry(OpenTelemetry otel) {
        this.otel = otel;
        this.tracer = otel.getTracer(SCOPE);
        this.meter = otel.getMeter(SCOPE);
        this.propagator = otel.getPropagators().getTextMapPropagator();
    }

    static String serviceName(Map<String, String> env) {
        var name = env.getOrDefault("OTEL_SERVICE_NAME", "");
        return name.isEmpty() ? SERVICE_NAME : name;
    }

    static Telemetry create(Map<String, String> env, String version) {
        if (env.getOrDefault("OTEL_EXPORTER_OTLP_ENDPOINT", "").isEmpty()) {
            // 받은 trace_id는 그대로 로그와 다음 서비스에 전한다.
            return new Telemetry(OpenTelemetry.propagating(ContextPropagators.create(W3CTraceContextPropagator.getInstance())));
        }
        var settings = new HashMap<String, String>();
        settings.put("otel.logs.exporter", "none"); // 로그는 stdout으로만 보낸다.
        env.forEach((name, value) -> {
            if (name.startsWith("OTEL_")) settings.put(name.toLowerCase(Locale.ROOT).replace('_', '.'), value);
        });
        settings.put("otel.service.name", serviceName(env));
        settings.merge("otel.resource.attributes", "service.version=" + version, (given, own) -> given + "," + own);
        // 수집기 접속을 기다리지 않으므로 수집기가 없어도 시작이 늦어지지 않는다.
        return new Telemetry(AutoConfiguredOpenTelemetrySdk.builder()
                .addPropertiesCustomizer(config -> settings)
                .disableShutdownHook()
                .build()
                .getOpenTelemetrySdk());
    }

    DoubleHistogram duration(String name, List<Double> boundaries) {
        return meter.histogramBuilder(name).setUnit("s").setExplicitBucketBoundariesAdvice(boundaries).build();
    }

    /** 남은 추적과 지표를 보낸다. */
    void close(Duration timeout) {
        if (otel instanceof OpenTelemetrySdk sdk) sdk.shutdown().join(timeout.toMillis(), TimeUnit.MILLISECONDS);
    }
}
