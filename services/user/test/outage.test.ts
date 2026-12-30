import assert from 'node:assert/strict';
import { suite, test, type TestContext } from 'node:test';
import { setTimeout as sleep } from 'node:timers/promises';
import { isDeepStrictEqual } from 'node:util';
import { QUERY_TIMEOUT_MS } from '../src/db';
import { DbProxy, eventually, Instance, newDatabase, PASSWORD, rejects, status } from './helpers';

async function throughProxy(t: TestContext, url?: string) {
  const proxy = new DbProxy(url ?? (await newDatabase(t)));
  await proxy.start();
  t.after(() => proxy.stop());
  return proxy;
}

async function checkOutage(i: Instance, token: string) {
  await eventually('NOT_SERVING', async () => (await i.healthStatus()) === 'NOT_SERVING');
  assert.equal(await i.healthStatus('shop.user.v1.UserService'), 'NOT_SERVING');
  const calls = [() => i.getSession(token), () => i.logOut(token), () => i.logIn('outage@test.invalid'), () => i.signUp('new@test.invalid')];
  await Promise.all(calls.map(async (call) => {
    const begin = Date.now();
    const message = await rejects(status.UNAVAILABLE, call());
    assert.doesNotMatch(message, /[a-z]{3}|\d/i, '내부 오류를 노출함');
    assert.ok(Date.now() - begin < 4000, '응답이 늦음');
  }));
}

void suite('DB 장애와 종료', { concurrency: true }, () => {
  test('끊겼다 돌아오면 재시작 없이 회복한다', async (t) => {
    const proxy = await throughProxy(t);
    const i = await Instance.start(t, proxy.url);
    const s = await i.signUp('outage@test.invalid');
    proxy.stop();
    await checkOutage(i, s.sessionToken);
    // 장애 중의 로그인 시도는 실패 횟수로 세지 않는다.
    for (let n = 0; n < 12; n++) await rejects(status.UNAVAILABLE, i.logIn('outage@test.invalid', PASSWORD));
    await proxy.start();
    await eventually('SERVING', async () => (await i.healthStatus()) === 'SERVING');
    assert.deepEqual(await i.getSession(s.sessionToken), s.user);
    await i.logIn('outage@test.invalid');
  });

  test('연결은 있는데 응답이 멈춰도 회복한다', async (t) => {
    const url = await newDatabase(t);
    const proxy = await throughProxy(t, url);
    // 운영의 제한 시간을 그대로 쓴다. CPU가 모자라면 정상인 요청도 제한을 넘길 수 있으므로 준비는 다른 인스턴스로 한다.
    const i = await Instance.start(t, proxy.url, { queryTimeoutMs: QUERY_TIMEOUT_MS });
    const s = await (await Instance.start(t, url)).signUp('outage@test.invalid');
    const found = () => i.getSession(s.sessionToken).then((user) => user, () => undefined);
    await eventually('연결', async () => (await found()) !== undefined);
    proxy.frozen = true;
    await checkOutage(i, s.sessionToken);
    proxy.frozen = false;
    await eventually('SERVING', async () => (await i.healthStatus()) === 'SERVING');
    await eventually('조회', async () => isDeepStrictEqual(await found(), s.user));
  });

  test('DB가 멈춘 상태에서도 제때 종료한다', async (t) => {
    const proxy = await throughProxy(t);
    const i = await Instance.start(t, proxy.url);
    await i.signUp('outage@test.invalid');
    proxy.frozen = true;
    const begin = Date.now();
    await i.stop();
    assert.ok(Date.now() - begin < 9000);
  });

  test('종료할 때 처리 중인 요청은 끝까지 처리한다', async (t) => {
    const i = await Instance.start(t);
    const email = 'drain@test.invalid';
    await i.signUp(email);
    const before = i.hasher.calls;
    const pending = i.logIn(email);
    await eventually('해시 계산 시작', () => i.hasher.calls > before);
    await i.shutdown();
    assert.equal((await pending).user?.email, email);
  });

  test('늦게 뜬 DB를 기다리고, 기다리는 시간에는 끝이 있다', async (t) => {
    const proxy = await throughProxy(t);
    proxy.stop();
    const starting = Instance.start(t, proxy.url);
    await sleep(1500);
    await proxy.start();
    await (await starting).signUp('late@test.invalid');

    const down = await throughProxy(t);
    down.stop();
    await assert.rejects(Instance.start(t, down.url, { connectTimeoutMs: 1000 }), /DB에 접속하지 못함/);
  });
});
