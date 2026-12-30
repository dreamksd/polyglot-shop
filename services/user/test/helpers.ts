import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import net from 'node:net';
import { after, type TestContext } from 'node:test';
import { setTimeout as sleep } from 'node:timers/promises';
import * as grpc from '@grpc/grpc-js';
import { service as healthService } from 'grpc-health-check';
import pg from 'pg';
import { start, type App, type Options } from '../src/app';
import { Logger } from '../src/log';
import { PasswordHasher } from '../src/password';
import { userService } from '../src/proto';

export const status = grpc.status;
export const PASSWORD = 'correct horse 42';

const adminUrl = process.env['TEST_DATABASE_URL'] ?? '';
assert.ok(adminUrl, 'TEST_DATABASE_URL이 필요합니다');

// 요청에 쓴 이메일, 비밀번호, 토큰, IP를 모두 기억했다가 파일이 끝날 때 전체 로그에서 찾는다.
const secrets = new Set<string>();
const logs: string[] = [];
export const remember = (...values: string[]) => {
  for (const v of values) if (v.trim().length >= 7) secrets.add(v.trim()).add(v.trim().toLowerCase());
};
export function assertNoSecrets(where: string, text: string) {
  for (const s of secrets) assert.ok(!text.includes(s), `${where}에 비밀 값이 있음: ${s}`);
}
after(() => {
  assert.ok(secrets.size > 0 && logs.length > 0, '로그 검사가 비어 있음');
  assertNoSecrets('로그', logs.join(''));
  for (const line of logs) {
    const entry = JSON.parse(line) as Record<string, unknown>;
    for (const field of ['time', 'level', 'msg', 'service']) assert.equal(typeof entry[field], 'string', line);
  }
});

/** 계산 횟수를 세는 해시 계산기. */
export class CountingHasher extends PasswordHasher {
  calls = 0;
  protected override derive(...args: Parameters<PasswordHasher['derive']>) {
    this.calls++;
    return super.derive(...args);
  }
}

export async function adminQuery(url: string, sql: string, values: unknown[] = []) {
  const client = new pg.Client(url);
  await client.connect();
  try {
    return (await client.query(sql, values)).rows as Record<string, unknown>[];
  } finally {
    await client.end();
  }
}

/** 테스트마다 빈 DB를 하나씩 만든다. */
export async function newDatabase(t: TestContext) {
  const name = `t_${randomBytes(8).toString('hex')}`;
  await adminQuery(adminUrl, `CREATE DATABASE ${name}`);
  t.after(() => adminQuery(adminUrl, `DROP DATABASE ${name} WITH (FORCE)`));
  const url = new URL(adminUrl);
  url.pathname = `/${name}`;
  return url.toString();
}

export async function eventually(what: string, check: () => Promise<boolean> | boolean, ms = 10_000) {
  const deadline = Date.now() + ms;
  while (!(await check())) {
    assert.ok(Date.now() < deadline, `${what}: ${ms}ms 안에 되지 않음`);
    await sleep(50);
  }
}

interface Method<Req, Res> {
  path: string;
  requestSerialize(value: Req): Buffer;
  responseDeserialize(bytes: Buffer): Res;
}

export class Instance {
  readonly hasher = new CountingHasher();
  readonly logs: string[] = [];
  clock = Date.now();
  private app!: App;
  private client!: grpc.Client;
  private health!: grpc.Client;

  static async start(t: TestContext, databaseUrl?: string, options: Partial<Options> = {}) {
    const i = new Instance();
    const url = databaseUrl ?? (await newDatabase(t));
    i.app = await start({
      databaseUrl: url,
      port: 0,
      version: 'test-sha',
      signupLimitPerHour: 30,
      connectTimeoutMs: 30_000,
      // 여러 서비스를 한꺼번에 띄워 CPU가 모자라면 운영의 제한 1.5초를 넘길 수 있다. 제한 자체는 outage.test.ts가 확인한다.
      queryTimeoutMs: 30_000,
      now: () => i.clock,
      hasher: i.hasher,
      log: new Logger((line) => {
        i.logs.push(line);
        logs.push(line);
      }),
      ...options,
    });
    const address = `127.0.0.1:${i.app.port}`;
    i.client = new grpc.Client(address, grpc.credentials.createInsecure());
    i.health = new grpc.Client(address, grpc.credentials.createInsecure());
    t.after(() => i.stop());
    t.after(() => {
      if (!t.passed) for (const line of i.logs) if (/"level":"(WARN|ERROR)"/.test(line)) process.stdout.write(line);
    });
    await eventually('SERVING', async () => (await i.healthStatus()) === 'SERVING');
    return i;
  }

  /** 연결된 클라이언트를 두고 서비스만 종료한다. */
  shutdown = () => this.app.stop();

  async stop() {
    this.client.close();
    this.health.close();
    await this.app.stop();
  }

  private call<Req, Res>(client: grpc.Client, method: Method<Req, Res>, request: Req, metadata = new grpc.Metadata()) {
    return new Promise<Res>((resolve, reject) => {
      client.makeUnaryRequest(
        method.path,
        method.requestSerialize,
        method.responseDeserialize,
        request,
        metadata,
        { deadline: Date.now() + 40_000 },
        (err, value) => (err ? reject(err) : resolve(value as Res)),
      );
    });
  }

  async signUp(email: string, password = PASSWORD, clientIp = '203.0.113.5') {
    remember(email, password, clientIp);
    const s = await this.call(this.client, userService.SignUp, { email, password, clientIp });
    remember(s.sessionToken);
    return s;
  }
  async logIn(email: string, password = PASSWORD, clientIp = '203.0.113.5', metadata?: grpc.Metadata) {
    remember(email, password, clientIp);
    const s = await this.call(this.client, userService.LogIn, { email, password, clientIp }, metadata);
    remember(s.sessionToken);
    return s;
  }
  getSession(sessionToken: string) {
    remember(sessionToken);
    return this.call(this.client, userService.GetSession, { sessionToken });
  }
  logOut(sessionToken: string) {
    remember(sessionToken);
    return this.call(this.client, userService.LogOut, { sessionToken });
  }
  async healthStatus(service = '') {
    const check = healthService['Check'] as Method<object, { status: string }>;
    return (await this.call(this.health, check, { service })).status;
  }
}

/** 기대한 코드로 실패하는지 확인하고 문구를 돌려준다. */
export async function rejects(code: grpc.status, call: Promise<unknown>): Promise<string> {
  try {
    await call;
  } catch (err) {
    const e = err as grpc.ServiceError;
    assert.equal(grpc.status[e.code], grpc.status[code], e.details);
    assertNoSecrets('오류 문구', e.details);
    return e.details;
  }
  return assert.fail(`${grpc.status[code]}가 아니라 성공함`);
}

/** 서비스와 PostgreSQL 사이의 TCP 중계기. 연결을 끊거나 응답만 멈춘다. */
export class DbProxy {
  private readonly sockets = new Set<net.Socket>();
  private readonly target: URL;
  private server?: net.Server;
  private port = 0;
  frozen = false;

  constructor(url: string) {
    this.target = new URL(url);
  }
  get url() {
    const u = new URL(this.target);
    u.hostname = '127.0.0.1';
    u.port = String(this.port);
    return u.toString();
  }
  async start() {
    const server = net.createServer((client) => {
      const upstream = net.connect(Number(this.target.port || 5432), this.target.hostname);
      const pipe = (from: net.Socket, to: net.Socket) => {
        this.sockets.add(from);
        from.on('data', (d) => {
          if (!this.frozen) to.write(d);
        });
        from.on('error', () => {});
        from.on('close', () => {
          this.sockets.delete(from);
          to.destroy();
        });
      };
      pipe(client, upstream);
      pipe(upstream, client);
    });
    await new Promise<void>((resolve) => server.listen(this.port, '127.0.0.1', resolve));
    this.port = (server.address() as net.AddressInfo).port;
    this.server = server;
  }
  stop() {
    this.server?.close();
    for (const s of this.sockets) s.destroy();
  }
}
