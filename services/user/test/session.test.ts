import assert from 'node:assert/strict';
import { suite, test } from 'node:test';
import { eventually, adminQuery, Instance, newDatabase, PASSWORD, rejects, status } from './helpers';

const DAY = 24 * 3600 * 1000;

void suite('가입, 로그인, 세션', { concurrency: true }, () => {
  test('가입 → 조회 → 로그아웃', async (t) => {
    const i = await Instance.start(t);
    const s = await i.signUp('shopper@test.invalid');
    assert.match(s.user?.id ?? '', /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    assert.equal(s.user?.email, 'shopper@test.invalid');
    assert.match(s.sessionToken, /^[A-Za-z0-9_-]{43}$/);
    assert.equal(s.expiresAtUnix, Math.floor((i.clock + 7 * DAY) / 1000));
    assert.deepEqual(await i.getSession(s.sessionToken), s.user);

    const other = await i.logIn('shopper@test.invalid');
    assert.deepEqual(other.user, s.user);
    assert.notEqual(other.sessionToken, s.sessionToken);

    await i.logOut(s.sessionToken);
    await rejects(status.UNAUTHENTICATED, i.getSession(s.sessionToken));
    await i.logOut(s.sessionToken);
    await i.logOut('');
    assert.deepEqual(await i.getSession(other.sessionToken), s.user, '다른 세션은 유지된다');
    for (const bad of ['', 'x', 'a\0b', `${other.sessionToken}=`]) await rejects(status.UNAUTHENTICATED, i.getSession(bad));
  });

  test('DB에는 해시만 저장한다', async (t) => {
    const url = await newDatabase(t);
    const i = await Instance.start(t, url);
    const { sessionToken } = await i.signUp('hash@test.invalid');
    const [user] = await adminQuery(url, 'SELECT * FROM users');
    assert.match(String(user?.['password_hash']), /^\$argon2id\$v=19\$m=19456,t=2,p=1\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$/);
    const dump = JSON.stringify(await adminQuery(url, 'SELECT u::text AS u, s::text AS s FROM users u JOIN sessions s ON s.user_id = u.id'));
    assert.ok(dump.includes('hash@test.invalid'));
    for (const raw of [PASSWORD, sessionToken]) {
      for (const form of [raw, Buffer.from(raw).toString('hex')]) assert.ok(!dump.includes(form));
    }
    assert.ok(!dump.includes(Buffer.from(sessionToken, 'base64url').toString('hex')));
  });

  test('없는 이메일과 틀린 비밀번호를 구분할 수 없다', async (t) => {
    const i = await Instance.start(t);
    await i.signUp('known@test.invalid');
    const failures: [string, string][] = [
      ['known@test.invalid', 'wrong password'],
      ['unknown@test.invalid', 'wrong password'],
      ['malformed', 'wrong password'],
      ['known@test.invalid', ''],
      ['nul\0@test.invalid', 'wrong password'],
    ];
    const messages = new Set<string>();
    for (const [email, password] of failures) {
      const before = i.hasher.calls;
      messages.add(await rejects(status.UNAUTHENTICATED, i.logIn(email, password)));
      assert.equal(i.hasher.calls, before + 1, `해시를 계산하지 않음: ${JSON.stringify(email)}`);
    }
    assert.equal(messages.size, 1);
  });

  test('형식 오류', async (t) => {
    const i = await Instance.start(t);
    const local = (n: number) => 'a'.repeat(n - '@test.invalid'.length) + '@test.invalid';
    const badEmails = ['', '   ', 'a@b', 'plain', '@test.invalid', 'a@', 'a b@test.invalid', 'a@b@test.invalid', 'a@.invalid',
      'a@test.', 'a\u0007@test.invalid', 'a\0@test.invalid', local(255)];
    for (const email of badEmails) await rejects(status.INVALID_ARGUMENT, i.signUp(email));
    for (const password of ['', '7chars!', 'x'.repeat(129), '가'.repeat(129)]) {
      await rejects(status.INVALID_ARGUMENT, i.signUp('format@test.invalid', password));
    }
    assert.equal(i.hasher.calls, 0, '형식이 틀리면 해시를 계산하지 않는다');
    await i.signUp(local(254));
    await i.signUp('min@test.invalid', '가나다라마바사아'.normalize('NFD')); // NFC로 8자
    await i.signUp('max@test.invalid', '😀'.repeat(128));
  });

  test('만료된 세션은 거부되고 정리된다', async (t) => {
    const url = await newDatabase(t);
    const i = await Instance.start(t, url, { cleanupIntervalMs: 200 });
    const old = await i.signUp('expire@test.invalid');
    i.clock += 3 * DAY;
    const fresh = await i.logIn('expire@test.invalid');
    i.clock += 4 * DAY - 1000;
    await i.getSession(old.sessionToken);
    i.clock += 1000;
    await rejects(status.UNAUTHENTICATED, i.getSession(old.sessionToken));
    const count = async () => (await adminQuery(url, 'SELECT count(*)::int AS n FROM sessions'))[0]?.['n'];
    await eventually('만료된 세션 정리', async () => (await count()) === 1);
    await i.getSession(fresh.sessionToken);
  });

  test('동시 가입은 하나만 성공한다', async (t) => {
    const url = await newDatabase(t);
    const i = await Instance.start(t, url);
    const variants = ['race@test.invalid', 'RACE@Test.Invalid', '  race@test.invalid', 'Race@test.invalid \t'];
    const results = await Promise.allSettled(Array.from({ length: 10 }, (_, n) => i.signUp(variants[n % 4] ?? '')));
    assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
    for (const r of results) if (r.status === 'rejected') await rejects(status.ALREADY_EXISTS, Promise.reject(r.reason as Error));
    const rows = await adminQuery(url, 'SELECT email, (SELECT count(*)::int FROM sessions) AS sessions FROM users');
    assert.deepEqual(rows, [{ email: 'race@test.invalid', sessions: 1 }]);
  });

  test('이메일 표기와 비밀번호 입력 방식이 달라도 같은 계정이다', async (t) => {
    const i = await Instance.start(t);
    const password = '한글비밀번호입니다';
    assert.notEqual(password.normalize('NFC'), password.normalize('NFD'));
    const a = await i.signUp('Shopper@Test.invalid ', password.normalize('NFD'));
    const b = await i.logIn(' shopper@test.invalid', password.normalize('NFC'));
    const c = await i.logIn('SHOPPER@TEST.INVALID', password.normalize('NFD'));
    assert.equal(a.user?.email, 'shopper@test.invalid');
    assert.deepEqual(b.user, a.user);
    assert.deepEqual(c.user, a.user);
  });

  test('마이그레이션을 두 번 실행해도 결과가 같다', async (t) => {
    const url = await newDatabase(t);
    const schema = () => adminQuery(url, `SELECT table_name, column_name, data_type, is_nullable FROM information_schema.columns
      WHERE table_schema = 'public' ORDER BY 1, 2`);
    const versions = () => adminQuery(url, 'SELECT version, applied_at::text FROM schema_migrations ORDER BY 1');
    const [first, second] = await Promise.all([Instance.start(t, url), Instance.start(t, url)]); // 동시에 시작해도 된다
    const session = await first.signUp('migrate@test.invalid');
    const before = [await schema(), await versions()];
    assert.ok(before.every((rows) => rows.length > 0));
    await second.stop();
    const third = await Instance.start(t, url);
    assert.deepEqual([await schema(), await versions()], before);
    assert.deepEqual(await third.getSession(session.sessionToken), session.user);
  });
});
