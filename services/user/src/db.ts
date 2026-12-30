import { readdir, readFile } from 'node:fs/promises';
import path from 'node:path';
import { performance } from 'node:perf_hooks';
import { setTimeout as sleep } from 'node:timers/promises';
import { SpanKind, SpanStatusCode } from '@opentelemetry/api';
import pg from 'pg';
import { describe, type Logger } from './log';
import type { Telemetry } from './telemetry';

const MIGRATIONS = path.join(__dirname, '../../migrations');
const ATTEMPT_TIMEOUT_MS = 3000;
const RETRY_INTERVAL_MS = 500;
const MIGRATION_TIMEOUT_MS = 60_000;
// 여러 인스턴스가 동시에 시작해도 마이그레이션은 하나씩 실행한다.
const MIGRATION_LOCK = 7_205_002;
/** 요청 하나가 DB 접속과 쿼리 각각을 기다리는 시간 */
export const QUERY_TIMEOUT_MS = 1500;
const PROBE_TIMEOUT_MS = 1000;

/** DB에 닿지 못했거나 제때 답하지 않았다. 원인은 cause에 있다. */
export class DatabaseUnavailable extends Error {}

/** 요청 처리용 연결 풀. SQL은 기록하지만 매개변수는 기록하지 않는다. */
export class Database {
  private readonly pool: pg.Pool;
  private readonly duration;

  constructor(
    url: string,
    private readonly telemetry: Telemetry,
    log: Logger,
    queryTimeoutMs = QUERY_TIMEOUT_MS,
  ) {
    this.pool = newPool(url, 5, queryTimeoutMs);
    // 쉬고 있던 연결이 끊기면 풀이 스스로 버리고 새로 만든다. 처리하지 않으면 프로세스가 죽는다.
    this.pool.on('error', (err) => log.warn('쉬던 DB 연결이 끊김', { error: describe(err) }));
    this.duration = telemetry.meter.createHistogram('db.client.operation.duration', {
      unit: 's',
      advice: { explicitBucketBoundaries: [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10] },
    });
  }

  /** name은 추적에 보일 이름이다. 예: "SELECT users" */
  async query<Row extends pg.QueryResultRow>(name: string, sql: string, values: unknown[]): Promise<Row[]> {
    const attributes = { 'db.system.name': 'postgresql', 'db.operation.name': name.split(' ')[0] };
    const span = this.telemetry.tracer.startSpan(name, { kind: SpanKind.CLIENT, attributes: { ...attributes, 'db.query.text': sql } });
    const begin = performance.now();
    try {
      return (await this.pool.query<Row>(sql, values)).rows;
    } catch (err) {
      span.setStatus({ code: SpanStatusCode.ERROR });
      throw isUnavailable(err) ? new DatabaseUnavailable('DB를 사용할 수 없음', { cause: err }) : err;
    } finally {
      this.duration.record((performance.now() - begin) / 1000, attributes);
      span.end();
    }
  }

  close = () => this.pool.end();
}

/** 상태 확인 전용 연결 하나. 주기적인 확인이 추적과 지표를 채우지 않도록 계측하지 않는다. */
export class Probe {
  private readonly pool: pg.Pool;

  constructor(url: string) {
    this.pool = newPool(url, 1, PROBE_TIMEOUT_MS);
    this.pool.on('error', () => {}); // 다음 확인에서 드러난다.
  }
  async ping() {
    await this.pool.query('SELECT 1');
  }
  close = () => this.pool.end();
}

function newPool(url: string, max: number, timeout: number) {
  return new pg.Pool({
    connectionString: url,
    max,
    connectionTimeoutMillis: timeout,
    query_timeout: timeout,
    statement_timeout: timeout,
  });
}

function isUnavailable(err: unknown): boolean {
  // 접속 실패, 끊긴 연결, 시간 초과
  if (!(err instanceof pg.DatabaseError)) return true;
  // 연결 오류, 자원 부족, 서버 종료·취소
  return ['08', '53', '57'].includes(err.code?.slice(0, 2) ?? '');
}

/** maxWaitMs 동안 접속을 재시도한 뒤 아직 적용하지 않은 마이그레이션을 적용한다. */
export async function migrate(url: string, maxWaitMs: number, log: Logger, signal?: AbortSignal) {
  const client = await connect(url, maxWaitMs, log, signal);
  try {
    // 전체를 한 트랜잭션으로 묶어 중간 상태가 남지 않게 한다.
    await client.query('BEGIN');
    await client.query('SELECT pg_advisory_xact_lock($1)', [MIGRATION_LOCK]);
    await client.query(`CREATE TABLE IF NOT EXISTS schema_migrations (
      version    text PRIMARY KEY,
      applied_at timestamptz NOT NULL DEFAULT now()
    )`);
    for (const name of (await readdir(MIGRATIONS)).filter((f) => f.endsWith('.sql')).sort()) {
      const { rowCount } = await client.query('INSERT INTO schema_migrations (version) VALUES ($1) ON CONFLICT DO NOTHING', [name]);
      if (rowCount === 0) continue;
      await client.query(await readFile(path.join(MIGRATIONS, name), 'utf8'));
      log.info('마이그레이션 적용', { version: name });
    }
    await client.query('COMMIT');
  } finally {
    await client.end(); // 커밋하지 못했으면 연결을 끊을 때 되돌려진다.
  }
}

async function connect(url: string, maxWaitMs: number, log: Logger, signal?: AbortSignal): Promise<pg.Client> {
  const deadline = Date.now() + maxWaitMs;
  for (;;) {
    const client = new pg.Client({
      connectionString: url,
      connectionTimeoutMillis: ATTEMPT_TIMEOUT_MS,
      query_timeout: MIGRATION_TIMEOUT_MS,
    });
    client.on('error', () => {}); // 진행 중인 쿼리도 같은 오류로 실패한다.
    try {
      await client.connect();
      return client;
    } catch (err) {
      log.warn('DB 접속 대기 중', { error: describe(err) });
      if (Date.now() + RETRY_INTERVAL_MS >= deadline) throw new Error(`DB에 접속하지 못함: ${describe(err)}`);
      await sleep(RETRY_INTERVAL_MS, undefined, { signal });
    }
  }
}
