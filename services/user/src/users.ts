import { createHash, randomBytes } from 'node:crypto';
import { status } from '@grpc/grpc-js';
import type { Database } from './db';
import type { LogInRequest__Output as LogInRequest } from './genproto/shop/user/v1/LogInRequest';
import type { SessionResponse } from './genproto/shop/user/v1/SessionResponse';
import type { SignUpRequest__Output as SignUpRequest } from './genproto/shop/user/v1/SignUpRequest';
import type { User } from './genproto/shop/user/v1/User';
import { ipKey, type AttemptLimiter, type Rule } from './limits';
import { HasherBusy, type PasswordHasher } from './password';
import { RpcError } from './rpc';
import type { Telemetry } from './telemetry';

const MINUTE_MS = 60_000;
const LOGIN_WINDOW_MS = 15 * MINUTE_MS;
const SIGNUP_WINDOW_MS = 60 * MINUTE_MS;
const SESSION_MS = 7 * 24 * 60 * MINUTE_MS;

const MAX_EMAIL_CHARS = 254;
const MIN_PASSWORD_CHARS = 8;
const MAX_PASSWORD_CHARS = 128;
// @가 하나이고, 도메인은 점으로 나뉜 빈칸 없는 이름 두 개 이상이다. 공백과 제어 문자는 어디에도 없다.
const EMAIL = /^[^\s\p{Cc}@]+@[^\s\p{Cc}@.]+(\.[^\s\p{Cc}@.]+)+$/u;
const TOKEN = /^[A-Za-z0-9_-]{43}$/;

export interface Deps {
  db: Database;
  hasher: PasswordHasher;
  limiter: AttemptLimiter;
  telemetry: Telemetry;
  now: () => number;
  signupLimitPerHour: number;
}

/** 회원과 세션. 오류 문구에는 요청 내용을 넣지 않는다. */
export class Users {
  private readonly signups;
  private readonly logins;

  constructor(private readonly deps: Deps) {
    const { meter } = deps.telemetry;
    this.signups = meter.createCounter('shop.signups', { description: '가입 시도의 결과' });
    this.logins = meter.createCounter('shop.logins', { description: '로그인 시도의 결과' });
    // 첫 번째 증가도 그래프에 보이도록 0부터 보낸다.
    for (const result of ['created', 'duplicate', 'invalid', 'limited']) this.signups.add(0, { result });
    for (const result of ['success', 'failed', 'limited']) this.logins.add(0, { result });
  }

  async signUp(request: SignUpRequest): Promise<SessionResponse> {
    const { db, hasher, limiter } = this.deps;
    const email = parseEmail(request.email);
    const password = request.password.normalize('NFC');
    const invalid = !email ? '이메일 형식이 올바르지 않습니다' : !validLength(password) ? '비밀번호는 8~128자여야 합니다' : undefined;
    if (!email || invalid) {
      this.signups.add(1, { result: 'invalid' });
      throw new RpcError(status.INVALID_ARGUMENT, invalid ?? '');
    }

    // 이미 가입한 이메일인지는 해시까지 계산한 뒤에 알려 준다. 가입 여부를 대량으로 알아내지 못하게 한다.
    const ip = ipKey(request.clientIp);
    const attempt = limiter.take([{ kind: 'signup', key: ip, limit: this.deps.signupLimitPerHour, windowMs: SIGNUP_WINDOW_MS }]);
    if (!attempt) {
      this.signups.add(1, { result: 'limited' });
      throw new RpcError(status.RESOURCE_EXHAUSTED, '가입 시도가 너무 많습니다. 잠시 후 다시 시도하세요');
    }
    let passwordHash: string;
    try {
      passwordHash = await hasher.hash(password);
    } catch (err) {
      attempt.refund();
      throw busyOr(err);
    }

    const session = this.newSession();
    const [user] = await db.query<{ id: string }>(
      'INSERT users, sessions',
      `WITH created AS (
         INSERT INTO users (email, password_hash) VALUES ($1, $2) ON CONFLICT (email) DO NOTHING RETURNING id
       )
       INSERT INTO sessions (token_hash, user_id, created_at, expires_at)
       SELECT $3, id, $4, $5 FROM created RETURNING user_id AS id`,
      [email, passwordHash, session.hash, session.createdAt, session.expiresAt],
    );
    if (!user) {
      this.signups.add(1, { result: 'duplicate' });
      throw new RpcError(status.ALREADY_EXISTS, '이미 가입한 이메일입니다');
    }
    this.signups.add(1, { result: 'created' });
    return session.respond({ id: user.id, email });
  }

  async logIn(request: LogInRequest): Promise<SessionResponse> {
    const { db, hasher, limiter } = this.deps;
    // 형식이 틀린 이메일도 없는 계정과 똑같이 처리한다.
    const email = parseEmail(request.email);
    const account = email ?? '';
    const ip = ipKey(request.clientIp);
    const pair: Rule = { kind: 'login-email-ip', key: `${account}\0${ip}`, limit: 10, windowMs: LOGIN_WINDOW_MS };
    const attempt = limiter.take([
      pair,
      { kind: 'login-ip', key: ip, limit: 50, windowMs: LOGIN_WINDOW_MS },
      { kind: 'login-email', key: account, limit: 100, windowMs: LOGIN_WINDOW_MS },
    ]);
    if (!attempt) {
      this.logins.add(1, { result: 'limited' });
      throw new RpcError(status.RESOURCE_EXHAUSTED, '로그인 시도가 너무 많습니다. 잠시 후 다시 시도하세요');
    }

    let response: SessionResponse | undefined;
    try {
      const [user] = email
        ? await db.query<{ id: string; password_hash: string }>('SELECT users', 'SELECT id, password_hash FROM users WHERE email = $1', [email])
        : [];
      if ((await hasher.verify(request.password.normalize('NFC'), user?.password_hash)) && user && email) {
        const session = this.newSession();
        await db.query('INSERT sessions', 'INSERT INTO sessions (token_hash, user_id, created_at, expires_at) VALUES ($1, $2, $3, $4)', [
          session.hash,
          user.id,
          session.createdAt,
          session.expiresAt,
        ]);
        response = session.respond({ id: user.id, email });
      }
    } catch (err) {
      attempt.refund(); // 비밀번호가 틀린 것이 아니다.
      throw busyOr(err);
    }
    if (!response) {
      this.logins.add(1, { result: 'failed' });
      throw new RpcError(status.UNAUTHENTICATED, '이메일 또는 비밀번호가 올바르지 않습니다');
    }
    attempt.refund();
    limiter.reset(pair);
    this.logins.add(1, { result: 'success' });
    return response;
  }

  async getSession(token: string): Promise<User> {
    const [user] = TOKEN.test(token)
      ? await this.deps.db.query<{ id: string; email: string }>(
          'SELECT sessions',
          `SELECT u.id, u.email FROM sessions s JOIN users u ON u.id = s.user_id
           WHERE s.token_hash = $1 AND s.expires_at > $2`,
          [hashToken(token), new Date(this.deps.now())],
        )
      : [];
    if (!user) throw new RpcError(status.UNAUTHENTICATED, '로그인이 필요합니다');
    return user;
  }

  async logOut(token: string): Promise<void> {
    if (!TOKEN.test(token)) return;
    await this.deps.db.query('DELETE sessions', 'DELETE FROM sessions WHERE token_hash = $1', [hashToken(token)]);
  }

  async deleteExpiredSessions(): Promise<void> {
    await this.deps.db.query('DELETE sessions', 'DELETE FROM sessions WHERE expires_at <= $1', [new Date(this.deps.now())]);
  }

  private newSession() {
    const token = randomBytes(32).toString('base64url');
    const now = this.deps.now();
    const expiresAt = new Date(now + SESSION_MS);
    return {
      hash: hashToken(token),
      createdAt: new Date(now),
      expiresAt,
      respond: (user: User): SessionResponse => ({
        user,
        sessionToken: token,
        expiresAtUnix: Math.floor(expiresAt.getTime() / 1000),
      }),
    };
  }
}

function parseEmail(raw: string): string | undefined {
  const email = raw.trim().toLowerCase();
  return charCount(email) <= MAX_EMAIL_CHARS && EMAIL.test(email) ? email : undefined;
}

function validLength(password: string): boolean {
  const n = charCount(password);
  return n >= MIN_PASSWORD_CHARS && n <= MAX_PASSWORD_CHARS;
}

/** UTF-16 단위가 아니라 유니코드 문자 수. 이모지 하나는 한 자다. */
const charCount = (s: string) => Array.from(s).length;

const hashToken = (token: string) => createHash('sha256').update(token).digest();

function busyOr(err: unknown): unknown {
  return err instanceof HasherBusy ? new RpcError(status.UNAVAILABLE, '요청이 많습니다. 잠시 후 다시 시도하세요') : err;
}
