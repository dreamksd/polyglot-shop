import { setTimeout as sleep } from 'node:timers/promises';
import * as grpc from '@grpc/grpc-js';
import { HealthImplementation } from 'grpc-health-check';
import { Database, migrate, Probe } from './db';
import type { GetSessionRequest__Output as GetSessionRequest } from './genproto/shop/user/v1/GetSessionRequest';
import type { LogOutRequest__Output as LogOutRequest } from './genproto/shop/user/v1/LogOutRequest';
import { AttemptLimiter } from './limits';
import { describe, type Logger } from './log';
import type { PasswordHasher } from './password';
import { USER_SERVICE_NAME, userService } from './proto';
import { instrument } from './rpc';
import { setupTelemetry } from './telemetry';
import { Users } from './users';

const PROBE_INTERVAL_MS = 1000;
const PURGE_INTERVAL_MS = 60_000;
const HOUR_MS = 3_600_000;
// 세 값의 합이 종료 제한 10초보다 작아야 한다.
const DRAIN_TIMEOUT_MS = 5000;
const CLOSE_TIMEOUT_MS = 1000;
const TELEMETRY_TIMEOUT_MS = 3000;
// frontend가 받는 본문은 16KB까지다.
const MAX_REQUEST_BYTES = 64 * 1024;

export interface Options {
  databaseUrl: string;
  port: number; // 0이면 빈 포트
  version: string;
  signupLimitPerHour: number;
  connectTimeoutMs: number; // 시작할 때 DB를 기다리는 최대 시간
  cleanupIntervalMs?: number;
  queryTimeoutMs?: number;
  now: () => number;
  hasher: PasswordHasher;
  log: Logger;
  signal?: AbortSignal; // 시작을 기다리는 중에 멈춘다
}

export interface App {
  port: number;
  stop(): Promise<void>;
}

export async function start(options: Options): Promise<App> {
  const { databaseUrl, log, now } = options;
  const telemetry = setupTelemetry(options.version, log);
  const stopTelemetry = () => within(TELEMETRY_TIMEOUT_MS, telemetry.shutdown());
  try {
    await migrate(databaseUrl, options.connectTimeoutMs, log, options.signal);
  } catch (err) {
    await stopTelemetry();
    throw err;
  }

  const db = new Database(databaseUrl, telemetry, log, options.queryTimeoutMs);
  const probe = new Probe(databaseUrl);
  const limiter = new AttemptLimiter(now);
  const users = new Users({ db, limiter, telemetry, now, hasher: options.hasher, signupLimitPerHour: options.signupLimitPerHour });

  const server = new grpc.Server({ 'grpc.max_receive_message_length': MAX_REQUEST_BYTES });
  const unary = instrument(telemetry, log);
  server.addService(userService, {
    SignUp: unary(`${USER_SERVICE_NAME}/SignUp`, users.signUp.bind(users)),
    LogIn: unary(`${USER_SERVICE_NAME}/LogIn`, users.logIn.bind(users)),
    GetSession: unary(`${USER_SERVICE_NAME}/GetSession`, (r: GetSessionRequest) => users.getSession(r.sessionToken)),
    LogOut: unary(`${USER_SERVICE_NAME}/LogOut`, async (r: LogOutRequest) => {
      await users.logOut(r.sessionToken);
      return {};
    }),
  });
  const health = new HealthImplementation();
  const setHealth = (status: 'SERVING' | 'NOT_SERVING') => {
    for (const name of ['', USER_SERVICE_NAME]) health.setStatus(name, status);
  };
  setHealth('NOT_SERVING');
  health.addToServer(server);

  // DB에 닿는지 주기적으로 확인해 health 상태에 반영한다.
  let serving = false;
  const stopProbe = repeat(PROBE_INTERVAL_MS, async () => {
    const error = await probe.ping().then(() => undefined, (err: unknown) => err ?? new Error());
    if (stopping || serving === !error) return;
    serving = !error;
    setHealth(serving ? 'SERVING' : 'NOT_SERVING');
    if (serving) log.info('DB 연결됨');
    else log.error('DB 연결 끊김', { error: describe(error) });
  });
  const stopCleanup = repeat(options.cleanupIntervalMs ?? HOUR_MS, () =>
    users.deleteExpiredSessions().catch((err: unknown) => {
      const cause = err instanceof Error && err.cause ? err.cause : err;
      log.warn('만료된 세션을 지우지 못함', { error: describe(cause) });
    }),
  );
  const purging = setInterval(() => limiter.purge(), PURGE_INTERVAL_MS);

  let stopping: Promise<void> | undefined;
  const stop = async () => {
    log.info('종료 시작');
    setHealth('NOT_SERVING');
    stopProbe();
    stopCleanup();
    clearInterval(purging);
    // 처리 중인 요청을 기다리고, 시간이 지나면 끊는다.
    await within(DRAIN_TIMEOUT_MS, new Promise<void>((resolve) => server.tryShutdown(() => resolve())));
    server.forceShutdown();
    await within(CLOSE_TIMEOUT_MS, Promise.allSettled([db.close(), probe.close()]));
    await stopTelemetry();
    log.info('종료 완료');
  };
  const app = { port: 0, stop: () => (stopping ??= stop()) };

  try {
    app.port = await new Promise<number>((resolve, reject) => {
      server.bindAsync(`0.0.0.0:${options.port}`, grpc.ServerCredentials.createInsecure(), (err, port) => (err ? reject(err) : resolve(port)));
    });
  } catch (err) {
    await app.stop();
    throw err;
  }
  log.info('서비스 시작', { port: app.port, version: options.version });
  return app;
}

/** 바로 한 번 실행하고, 끝날 때마다 간격을 두고 되풀이한다. 겹쳐서 실행하지 않는다. */
function repeat(intervalMs: number, task: () => Promise<void>): () => void {
  let stopped = false;
  let timer: NodeJS.Timeout | undefined;
  const run = async () => {
    await task();
    if (!stopped) timer = setTimeout(() => void run(), intervalMs);
  };
  void run();
  return () => {
    stopped = true;
    clearTimeout(timer);
  };
}

async function within(ms: number, work: Promise<unknown>) {
  const timeout = new AbortController();
  await Promise.race([work, sleep(ms, undefined, { signal: timeout.signal }).catch(() => {})]);
  timeout.abort();
}
