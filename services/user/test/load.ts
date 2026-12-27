// test.sh가 런타임 이미지에 부하를 줄 때 쓴다: load.js <주소>
// 로그인 50개를 동시에 보내는 일을 되풀이하고, 받은 세션 토큰을 한 줄에 하나씩 출력한다.
import assert from 'node:assert/strict';
import * as grpc from '@grpc/grpc-js';
import type { SessionResponse__Output as Session } from '../src/genproto/shop/user/v1/SessionResponse';
import { userService } from '../src/proto';

const ROUNDS = 5;
const CONCURRENT = 50;
const PASSWORD = 'load-test-password';
const email = (n: number) => `load${n}@test.invalid`;

const client = new grpc.Client(process.argv[2] ?? '', grpc.credentials.createInsecure());

function call(method: 'SignUp' | 'LogIn', n: number): Promise<{ code: grpc.status; token?: string }> {
  const { path, requestSerialize, responseDeserialize } = userService[method];
  const request = { email: email(n), password: PASSWORD, clientIp: `198.51.100.${n}` };
  return new Promise((resolve) => {
    client.makeUnaryRequest(path, requestSerialize, responseDeserialize, request, { deadline: Date.now() + 20_000 }, (err, value?: Session) =>
      resolve(err ? { code: err.code } : { code: grpc.status.OK, token: value?.sessionToken }),
    );
  });
}

async function main() {
  const users = Array.from({ length: CONCURRENT }, (_, n) => n);
  for (const n of users) assert.equal((await call('SignUp', n)).code, grpc.status.OK, '가입 실패');
  for (let round = 1; round <= ROUNDS; round++) {
    const results = await Promise.all(users.map((n) => call('LogIn', n)));
    const succeeded = results.filter((r) => r.code === grpc.status.OK);
    const busy = results.filter((r) => r.code === grpc.status.UNAVAILABLE);
    assert.equal(succeeded.length + busy.length, CONCURRENT, `예상하지 못한 결과: ${results.map((r) => r.code).join(' ')}`);
    // 동시에 2개를 계산하고 20개가 기다린다.
    assert.ok(succeeded.length >= 22, `${succeeded.length}개만 성공`);
    console.error(`${round}회: 성공 ${succeeded.length}, UNAVAILABLE ${busy.length}`);
    for (const r of succeeded) console.log(r.token);
  }
  client.close();
}
void main();
