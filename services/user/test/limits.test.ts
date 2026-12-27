import assert from 'node:assert/strict';
import { suite, test } from 'node:test';
import { AttemptLimiter, ipKey } from '../src/limits';
import { Instance, PASSWORD, rejects, remember, status } from './helpers';

const MINUTE = 60_000;
const WRONG = 'wrong password';

void suite('시도 제한', { concurrency: true }, () => {
  test('이메일+IP 10회', async (t) => {
    const i = await Instance.start(t);
    const [email, ip] = ['limit@test.invalid', '198.51.100.7'];
    await i.signUp(email);
    for (let n = 0; n < 9; n++) await rejects(status.UNAUTHENTICATED, i.logIn(email, WRONG, ip));
    await i.logIn(email, PASSWORD, ip); // 성공하면 이메일+IP 기록이 지워진다
    for (let n = 0; n < 10; n++) await rejects(status.UNAUTHENTICATED, i.logIn(email, WRONG, ip));
    const calls = i.hasher.calls;
    await rejects(status.RESOURCE_EXHAUSTED, i.logIn(email, PASSWORD, ip));
    await rejects(status.RESOURCE_EXHAUSTED, i.logIn(' LIMIT@test.invalid', PASSWORD, ip));
    await rejects(status.RESOURCE_EXHAUSTED, i.logIn(email, PASSWORD, `::ffff:${ip}`));
    assert.equal(i.hasher.calls, calls, '제한된 요청은 해시를 계산하지 않는다');
    await i.logIn(email, PASSWORD, '198.51.100.8');
    i.clock += 15 * MINUTE - 1000;
    await rejects(status.RESOURCE_EXHAUSTED, i.logIn(email, PASSWORD, ip));
    i.clock += 1000;
    await i.logIn(email, PASSWORD, ip);
  });

  test('동시에 보내도 10번을 넘겨 확인할 수 없다', async (t) => {
    const i = await Instance.start(t);
    const results = await Promise.allSettled(Array.from({ length: 20 }, () => i.logIn('burst@test.invalid', WRONG)));
    const codes = results.map((r) => (r.status === 'rejected' ? (r.reason as { code: number }).code : 0));
    const { UNAUTHENTICATED, RESOURCE_EXHAUSTED } = status;
    assert.deepEqual(codes.sort(), [...Array<number>(10).fill(RESOURCE_EXHAUSTED), ...Array<number>(10).fill(UNAUTHENTICATED)].sort());
  });

  test('IP 50회, IPv6는 /64로 묶는다', async (t) => {
    const i = await Instance.start(t);
    await i.signUp('ip@test.invalid');
    for (let n = 0; n < 50; n++) {
      await rejects(status.UNAUTHENTICATED, i.logIn(`ip${n}@test.invalid`, WRONG, `2001:db8:1:2::${(n + 1).toString(16)}`));
    }
    await rejects(status.RESOURCE_EXHAUSTED, i.logIn('ip@test.invalid', PASSWORD, '2001:DB8:1:2:ffff::1'));
    await i.logIn('ip@test.invalid', PASSWORD, '2001:db8:1:3::1');
  });

  test('이메일 100회. 성공한 로그인은 횟수에 들어가지 않는다', async (t) => {
    const i = await Instance.start(t);
    await i.signUp('spread@test.invalid');
    for (let n = 0; n < 99; n++) await rejects(status.UNAUTHENTICATED, i.logIn('spread@test.invalid', WRONG, `198.51.100.${n}`));
    for (let n = 0; n < 3; n++) await i.logIn('spread@test.invalid', PASSWORD, '192.0.2.10');
    await rejects(status.UNAUTHENTICATED, i.logIn('spread@test.invalid', WRONG, '192.0.2.11'));
    await rejects(status.RESOURCE_EXHAUSTED, i.logIn('spread@test.invalid', PASSWORD, '192.0.2.12'));
  });

  test('가입은 해시까지 간 시도만 센다', async (t) => {
    const i = await Instance.start(t, undefined, { signupLimitPerHour: 3 });
    const ip = '192.0.2.77';
    for (let n = 0; n < 5; n++) await rejects(status.INVALID_ARGUMENT, i.signUp('a@b', PASSWORD, ip));
    await i.signUp('one@test.invalid', PASSWORD, ip);
    await rejects(status.ALREADY_EXISTS, i.signUp('one@test.invalid', PASSWORD, ip));
    await i.signUp('two@test.invalid', PASSWORD, ip);
    await rejects(status.RESOURCE_EXHAUSTED, i.signUp('three@test.invalid', PASSWORD, ip));
    await i.signUp('three@test.invalid', PASSWORD, '192.0.2.78');
    i.clock += 60 * MINUTE;
    await i.signUp('four@test.invalid', PASSWORD, ip);
  });

  test('해시 대기열이 차면 UNAVAILABLE이고 실패 횟수로 세지 않는다', async (t) => {
    const i = await Instance.start(t);
    const attempts = () => Promise.allSettled(Array.from({ length: 60 }, (_, n) => i.logIn(`q${n}@test.invalid`, WRONG, `10.9.${n}.1`)));
    const codes = (await attempts()).map((r) => (r.status === 'rejected' ? (r.reason as { code: number }).code : 0));
    const computed = codes.filter((c) => c === status.UNAUTHENTICATED).length;
    assert.ok(computed >= 22 && computed < 60, `계산한 요청 ${computed}개`);
    assert.equal(codes.filter((c) => c === status.UNAVAILABLE).length, 60 - computed);
    assert.equal(i.hasher.calls, computed);
  });

  test('기록 수에 상한이 있고, 지난 기록은 지운다', () => {
    let now = 0;
    const limiter = new AttemptLimiter(() => now, 3);
    const take = (key: string) => limiter.take([{ kind: 'k', key, limit: 1, windowMs: 1000 }]);
    remember('unused-value');
    for (const key of ['a', 'b', 'c', 'd']) assert.ok(take(key));
    assert.equal(limiter.size, 3);
    assert.equal(take('d'), undefined);
    assert.ok(take('a'), '가장 오래된 기록부터 버린다');
    now = 1000;
    limiter.purge();
    assert.equal(limiter.size, 0);
  });

  test('IP 묶음', () => {
    assert.equal(ipKey('192.0.2.1'), '192.0.2.1');
    assert.equal(ipKey(' ::ffff:192.0.2.1 '), '192.0.2.1');
    assert.equal(ipKey('::FFFF:c000:201'), '192.0.2.1');
    assert.equal(ipKey('2001:db8::1'), ipKey('2001:0db8:0:0:ffff:1:2:3'));
    assert.notEqual(ipKey('2001:db8:0:1::1'), ipKey('2001:db8::1'));
    assert.equal(ipKey('fe80::1%eth0'), ipKey('fe80::2'));
    assert.equal(ipKey(''), ipKey('not-an-ip'));
  });
});
