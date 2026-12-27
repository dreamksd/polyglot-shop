import { performance } from 'node:perf_hooks';
import * as grpc from '@grpc/grpc-js';
import { context, ROOT_CONTEXT, SpanKind, SpanStatusCode, trace } from '@opentelemetry/api';
import { W3CTraceContextPropagator } from '@opentelemetry/core';
import { DatabaseUnavailable } from './db';
import { describe, type Logger } from './log';
import type { Telemetry } from './telemetry';

/** 호출자에게 그대로 전하는 오류. 문구에 요청 내용을 넣지 않는다. */
export class RpcError extends Error {
  constructor(
    readonly code: grpc.status,
    message: string,
  ) {
    super(message);
  }
}

const propagator = new W3CTraceContextPropagator();
const metadataGetter = {
  get: (m: grpc.Metadata, key: string) => m.get(key)[0]?.toString(),
  keys: (m: grpc.Metadata) => Object.keys(m.getMap()),
};
const SERVER_ERRORS = new Set([grpc.status.INTERNAL, grpc.status.UNAVAILABLE]);

/**
 * 요청 처리 함수를 gRPC 핸들러로 감싼다. 추적, 지표, 로그에는 메서드와 결과 코드만 남기고,
 * 예상하지 못한 오류는 원인을 로그에만 적는다.
 */
export function instrument({ tracer, meter }: Telemetry, log: Logger) {
  const duration = meter.createHistogram('rpc.server.call.duration', {
    unit: 's',
    advice: { explicitBucketBoundaries: [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10] },
  });

  return <Req, Res>(method: string, handle: (request: Req) => Promise<Res>): grpc.handleUnaryCall<Req, Res> =>
    (call, reply) => {
      const begin = performance.now();
      const parent = propagator.extract(ROOT_CONTEXT, call.metadata, metadataGetter);
      const span = tracer.startSpan(method, { kind: SpanKind.SERVER, attributes: { 'rpc.system.name': 'grpc', 'rpc.method': method } }, parent);
      void context.with(trace.setSpan(parent, span), async () => {
        let response: Res | null = null;
        let error: RpcError | null = null;
        try {
          response = await handle(call.request);
        } catch (err) {
          error = toRpcError(err, log);
        }
        // 호출자가 이미 떠났으면 결과가 전달되지 않는다.
        const code = call.cancelled ? grpc.status.CANCELLED : (error?.code ?? grpc.status.OK);
        const attributes = { 'rpc.system.name': 'grpc', 'rpc.method': method, 'rpc.status_code': grpc.status[code] };
        const seconds = (performance.now() - begin) / 1000;
        duration.record(seconds, attributes);
        const failed = SERVER_ERRORS.has(code);
        log[failed ? 'error' : 'info']('요청 처리', { method, code: grpc.status[code], duration_ms: Math.round(seconds * 1e6) / 1000 });
        span.setAttribute('rpc.status_code', grpc.status[code]);
        if (failed) span.setStatus({ code: SpanStatusCode.ERROR });
        span.end();
        reply(error && { code: error.code, details: error.message }, response);
      });
    };
}

function toRpcError(err: unknown, log: Logger): RpcError {
  if (err instanceof RpcError) return err;
  if (err instanceof DatabaseUnavailable) {
    log.error('DB를 사용할 수 없음', { error: describe(err.cause) });
    return new RpcError(grpc.status.UNAVAILABLE, '회원 정보를 잠시 사용할 수 없습니다');
  }
  log.error('요청 처리 실패', { error: describe(err), stack: err instanceof Error ? err.stack : undefined });
  return new RpcError(grpc.status.INTERNAL, '요청을 처리하지 못했습니다');
}
