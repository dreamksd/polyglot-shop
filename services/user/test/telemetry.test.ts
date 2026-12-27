import assert from 'node:assert/strict';
import path from 'node:path';
import { test } from 'node:test';
import * as grpc from '@grpc/grpc-js';
import { loadSync } from '@grpc/proto-loader';
import { assertNoSecrets, Instance, rejects, status } from './helpers';

interface Attribute { key: string; value: { stringValue: string } | null }
interface Span { traceId: Buffer; spanId: Buffer; parentSpanId: Buffer; name: string; kind: number }
interface TraceRequest { resourceSpans: { resource: { attributes: Attribute[] }; scopeSpans: { spans: Span[] }[] }[] }
interface MetricsRequest {
  resourceMetrics: { scopeMetrics: { metrics: { name: string; sum: { dataPoints: { asDouble: number; asInt: number; attributes: Attribute[] }[] } | null }[] }[] }[];
}

const OTLP = loadSync(path.join(__dirname, '../../test/otlp.proto'), { longs: Number, defaults: true });
const decoder = (name: string) => {
  const type = OTLP[`opentelemetry.proto.collector.${name}`];
  assert.ok(type && 'deserialize' in type);
  return type.deserialize as (b: Buffer) => object;
};

/** 받은 내용을 기억하는 가짜 OTLP 수집기. */
async function collector() {
  const raw: Buffer[] = [];
  const traces: TraceRequest[] = [];
  const metrics: MetricsRequest[] = [];
  const server = new grpc.Server();
  const accept = (service: string, type: string, into: object[]) => {
    const decode = decoder(type);
    server.addService(
      {
        Export: {
          path: `/opentelemetry.proto.collector.${service}/Export`,
          requestStream: false,
          responseStream: false,
          requestSerialize: (b: Buffer) => b,
          requestDeserialize: (b: Buffer) => b,
          responseSerialize: (b: Buffer) => b,
          responseDeserialize: (b: Buffer) => b,
        },
      },
      {
        Export: ((call, reply) => {
          raw.push(call.request);
          into.push(decode(call.request));
          reply(null, Buffer.alloc(0));
        }) as grpc.handleUnaryCall<Buffer, Buffer>,
      },
    );
  };
  accept('trace.v1.TraceService', 'TraceRequest', traces);
  accept('metrics.v1.MetricsService', 'MetricsRequest', metrics);
  const port = await new Promise<number>((resolve, reject) =>
    server.bindAsync('127.0.0.1:0', grpc.ServerCredentials.createInsecure(), (e, p) => (e ? reject(e) : resolve(p))),
  );
  return { raw, traces, metrics, port, stop: () => server.forceShutdown() };
}

test('추적과 지표를 보내고 비밀 값은 넣지 않는다', async (t) => {
  const c = await collector();
  t.after(c.stop);
  process.env['OTEL_EXPORTER_OTLP_ENDPOINT'] = `http://127.0.0.1:${c.port}`;
  process.env['OTEL_SERVICE_NAME'] = 'user';
  const i = await Instance.start(t);
  const session = await i.signUp('trace@test.invalid');
  await rejects(status.ALREADY_EXISTS, i.signUp('trace@test.invalid'));
  await rejects(status.INVALID_ARGUMENT, i.signUp('trace@test'));
  await rejects(status.UNAUTHENTICATED, i.logIn('trace@test.invalid', 'wrong password'));
  const metadata = new grpc.Metadata();
  const traceId = '0af7651916cd43dd8448eb211c80319c';
  metadata.set('traceparent', `00-${traceId}-b7ad6b7169203331-01`);
  await i.logIn('trace@test.invalid', undefined, undefined, metadata);
  await i.getSession(session.sessionToken);
  await i.stop();

  const resources = c.traces.flatMap((r) => r.resourceSpans);
  const spans = resources.flatMap((r) => r.scopeSpans).flatMap((s) => s.spans);
  assert.ok(!spans.some((s) => s.name.includes('Health')), '헬스체크가 추적됨');
  const linked = spans.filter((s) => s.traceId.toString('hex') === traceId);
  const server = linked.find((s) => s.kind === 2);
  assert.equal(server?.name, 'shop.user.v1.UserService/LogIn');
  assert.equal(server.parentSpanId.toString('hex'), 'b7ad6b7169203331');
  const db = linked.filter((s) => s.kind === 3);
  assert.deepEqual(db.map((s) => s.name).sort(), ['INSERT sessions', 'SELECT users']);
  assert.ok(db.every((s) => s.parentSpanId.equals(server.spanId)));

  const attributes = Object.fromEntries(resources.flatMap((r) => r.resource.attributes).map((a) => [a.key, a.value?.stringValue]));
  assert.equal(attributes['service.name'], 'user');
  assert.equal(attributes['service.version'], 'test-sha');

  const metrics = c.metrics.flatMap((r) => r.resourceMetrics).flatMap((r) => r.scopeMetrics).flatMap((s) => s.metrics);
  for (const name of ['rpc.server.call.duration', 'db.client.operation.duration']) {
    assert.ok(metrics.some((m) => m.name === name), `지표 ${name} 없음`);
  }
  const counts = (name: string) => {
    const points = metrics.findLast((m) => m.name === name)?.sum?.dataPoints ?? [];
    return Object.fromEntries(points.map((p) => [p.attributes.find((a) => a.key === 'result')?.value?.stringValue, p.asDouble || p.asInt]));
  };
  assert.deepEqual(counts('shop.signups'), { created: 1, duplicate: 1, invalid: 1, limited: 0 });
  assert.deepEqual(counts('shop.logins'), { success: 1, failed: 1, limited: 0 });
  assertNoSecrets('추적과 지표', Buffer.concat(c.raw).toString('latin1'));

  const line = i.logs.map((l) => JSON.parse(l) as Record<string, string>).find((l) => l['trace_id'] === traceId);
  assert.equal(line?.['span_id'], server.spanId.toString('hex'));
});

test('수집기가 멈춰 있어도 동작하고 제때 종료한다', async (t) => {
  process.env['OTEL_EXPORTER_OTLP_ENDPOINT'] = 'http://127.0.0.1:1';
  const i = await Instance.start(t);
  await i.signUp('dead@test.invalid');
  const begin = Date.now();
  await i.stop();
  assert.ok(Date.now() - begin < 5000);
});
