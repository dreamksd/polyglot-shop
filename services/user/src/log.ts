import { context, isSpanContextValid, trace } from '@opentelemetry/api';

type Level = 'INFO' | 'WARN' | 'ERROR';

export const serviceName = () => process.env['OTEL_SERVICE_NAME'] || 'user';

/** 한 줄 JSON 로거. 요청 처리 중이면 trace_id와 span_id를 붙인다. */
export class Logger {
  constructor(private readonly write: (line: string) => void = (line) => process.stdout.write(line)) {}

  info(msg: string, fields?: object) {
    this.log('INFO', msg, fields);
  }
  warn(msg: string, fields?: object) {
    this.log('WARN', msg, fields);
  }
  error(msg: string, fields?: object) {
    this.log('ERROR', msg, fields);
  }

  private log(level: Level, msg: string, fields?: object) {
    const span = trace.getSpanContext(context.active());
    const ids = span && isSpanContextValid(span) ? { trace_id: span.traceId, span_id: span.spanId } : {};
    this.write(JSON.stringify({ time: new Date().toISOString(), level, msg, service: serviceName(), ...fields, ...ids }) + '\n');
  }
}

/**
 * 로그에 남길 오류 내용. PostgreSQL 오류의 detail 같은 다른 필드에는 이메일 등 입력값이 들어갈 수 있어
 * 문구와 코드만 쓴다.
 */
export function describe(err: unknown): string {
  if (!(err instanceof Error)) return '알 수 없는 오류';
  const { code } = err as { code?: unknown };
  // 여러 주소로의 접속이 모두 실패한 AggregateError는 message가 비어 있다.
  return [err.message || err.name, typeof code === 'string' && !err.message.includes(code) ? `(${code})` : ''].join(' ').trim();
}
