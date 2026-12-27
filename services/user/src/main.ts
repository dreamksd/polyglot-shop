// user는 회원과 세션 gRPC 서비스다.
// `main.js healthcheck`는 실행 중인 서비스의 상태를 확인해 종료 코드로 알린다.
import { healthcheck } from './healthcheck';

function positiveInteger(name: string, fallback: number, max: number): number {
  const raw = process.env[name] || String(fallback);
  const value = Number(raw);
  if (!/^\d+$/.test(raw) || value < 1 || value > max) throw new Error(`${name}은(는) 1에서 ${max} 사이의 정수여야 합니다`);
  return value;
}
const port = () => positiveInteger('PORT', 50051, 65535);

async function serve() {
  // healthcheck가 불러오지 않도록 여기서 불러온다.
  const [{ start }, { describe, Logger }, { PasswordHasher }, { setLogger }] = await Promise.all([
    import('./app.js'),
    import('./log.js'),
    import('./password.js'),
    import('@grpc/grpc-js'),
  ]);
  const log = new Logger();
  const die = (err: unknown) => {
    log.error('서비스 종료', { error: describe(err) });
    process.exit(1);
  };
  process.on('uncaughtException', die);
  process.on('unhandledRejection', die);
  // 라이브러리의 경고도 다른 로그와 같은 JSON으로 남긴다.
  process.removeAllListeners('warning').on('warning', (w) => log.warn('Node.js 경고', { error: describe(w) }));
  setLogger({ error: (message: unknown) => log.warn('gRPC 오류', { error: String(message) }), info: () => {}, debug: () => {} });

  const aborter = new AbortController();
  const terminated = new Promise<void>((resolve) => {
    for (const signal of ['SIGTERM', 'SIGINT'] as const) process.on(signal, () => (aborter.abort(), resolve()));
  });
  try {
    const databaseUrl = process.env['DATABASE_URL'] ?? '';
    // 원문에는 비밀번호가 있을 수 있어 오류에 넣지 않는다.
    if (!URL.canParse(databaseUrl)) throw new Error('DATABASE_URL이 없거나 형식이 올바르지 않습니다');
    const app = await start({
      databaseUrl,
      port: port(),
      version: process.env['SERVICE_VERSION'] || 'dev',
      signupLimitPerHour: positiveInteger('SIGNUP_LIMIT_PER_HOUR', 30, 1_000_000),
      connectTimeoutMs: 30_000,
      now: Date.now,
      hasher: new PasswordHasher(),
      log,
      signal: aborter.signal,
    });
    await terminated;
    await app.stop();
  } catch (err) {
    if (!aborter.signal.aborted) return die(err);
  }
  process.exit(0);
}

if (process.argv[2] === 'healthcheck') {
  void healthcheck(port()).then((ok) => process.exit(ok ? 0 : 1));
} else {
  void serve();
}
