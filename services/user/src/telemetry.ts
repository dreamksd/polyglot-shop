import { context, createNoopMeter, diag, DiagLogLevel, ROOT_CONTEXT, trace, type Meter, type Tracer } from '@opentelemetry/api';
import { AsyncLocalStorageContextManager } from '@opentelemetry/context-async-hooks';
import { OTLPMetricExporter } from '@opentelemetry/exporter-metrics-otlp-grpc';
import { OTLPTraceExporter } from '@opentelemetry/exporter-trace-otlp-grpc';
import { defaultResource, resourceFromAttributes } from '@opentelemetry/resources';
import { MeterProvider, PeriodicExportingMetricReader } from '@opentelemetry/sdk-metrics';
import { AlwaysOnSampler, BatchSpanProcessor, ParentBasedSampler, TracerProvider } from '@opentelemetry/sdk-trace';
import { describe, serviceName, type Logger } from './log';

export interface Telemetry {
  tracer: Tracer;
  meter: Meter;
  shutdown(): Promise<void>;
}

const SCOPE = 'polyglot-shop/user';

/**
 * 표준 OTEL_* 환경 변수로 추적과 지표를 켠다. OTEL_EXPORTER_OTLP_ENDPOINT가 없으면 아무것도 내보내지 않는다.
 *
 * 자동 계측 라이브러리는 쓰지 않는다. 무엇을 기록하는지 rpc.ts와 db.ts에서 모두 볼 수 있어야
 * 이메일이나 토큰이 섞이지 않는다고 확신할 수 있고, 메모리도 덜 쓴다.
 */
export function setupTelemetry(version: string, log: Logger): Telemetry {
  context.setGlobalContextManager(new AsyncLocalStorageContextManager().enable());
  if (!process.env['OTEL_EXPORTER_OTLP_ENDPOINT']) {
    return { tracer: trace.getTracer(SCOPE), meter: createNoopMeter(), shutdown: async () => {} };
  }
  // 수집기 오류도 다른 로그와 같은 JSON으로 남긴다.
  // 모아 보내는 작업은 우연히 그때 처리하던 요청의 문맥에서 돌기도 한다. 그 요청의 trace_id를 붙이지 않는다.
  const warn = (message: string) =>
    context.with(ROOT_CONTEXT, () => log.warn('OpenTelemetry 오류', { error: summarize(message) }));
  const ignore = () => {};
  diag.setLogger({ error: warn, warn, info: ignore, debug: ignore, verbose: ignore }, { logLevel: DiagLogLevel.WARN, suppressOverrideMessage: true });

  const resource = defaultResource().merge(resourceFromAttributes({ 'service.name': serviceName(), 'service.version': version }));
  // exporter는 접속을 기다리지 않으므로 수집기가 없어도 시작이 늦어지지 않는다.
  const tracers = new TracerProvider({
    resource,
    sampler: new ParentBasedSampler({ root: new AlwaysOnSampler() }),
    spanProcessors: [new BatchSpanProcessor({ exporter: new OTLPTraceExporter() })],
  });
  const exportIntervalMillis = Number(process.env['OTEL_METRIC_EXPORT_INTERVAL']) || 60_000;
  const meters = new MeterProvider({
    resource,
    readers: [
      new PeriodicExportingMetricReader({
        exporter: new OTLPMetricExporter(),
        exportIntervalMillis,
        exportTimeoutMillis: Math.min(exportIntervalMillis, 10_000),
      }),
    ],
  });
  return {
    tracer: tracers.getTracer(SCOPE),
    meter: meters.getMeter(SCOPE),
    async shutdown() {
      for (const r of await Promise.allSettled([tracers.shutdown(), meters.shutdown()])) {
        if (r.status === 'rejected') log.warn('남은 추적·지표를 보내지 못함', { error: describe(r.reason) });
      }
    },
  };
}

/** SDK는 오류 객체 전체를 스택까지 JSON 문자열로 넘긴다. 문구만 남긴다. */
function summarize(message: string): string {
  try {
    const { message: inner } = JSON.parse(message) as { message?: unknown };
    return typeof inner === 'string' ? inner : message;
  } catch {
    return message;
  }
}
