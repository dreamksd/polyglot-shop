import { argon2, randomBytes, timingSafeEqual } from 'node:crypto';
import { promisify } from 'node:util';

const argon2Async = promisify(argon2);

interface Params {
  memory: number; // KiB
  passes: number;
  parallelism: number;
}
const PARAMS: Params = { memory: 19 * 1024, passes: 2, parallelism: 1 };
const SALT_BYTES = 16;
const HASH_BYTES = 32;

// 계산 하나가 19MiB를 쓴다. 동시에 처리하는 수를 묶어 컨테이너 메모리 상한을 지킨다.
const MAX_RUNNING = 2;
const MAX_WAITING = 20;

const PHC = /^\$argon2id\$v=19\$m=(\d+),t=(\d+),p=(\d+)\$([A-Za-z0-9+/]+)\$([A-Za-z0-9+/]+)$/;

/** 대기열이 가득 차서 계산하지 않았다. */
export class HasherBusy extends Error {}

/** Argon2id 해시를 만들고 확인한다. Node.js에 포함된 OpenSSL 구현을 쓴다. */
export class PasswordHasher {
  private running = 0;
  private readonly waiting: (() => void)[] = [];
  // 계정이 없을 때 비교할 값. 어떤 비밀번호와도 맞지 않는다.
  private readonly nobody = format(PARAMS, randomBytes(SALT_BYTES), randomBytes(HASH_BYTES));

  async hash(password: string): Promise<string> {
    const salt = randomBytes(SALT_BYTES);
    return format(PARAMS, salt, await this.limited(password, salt, HASH_BYTES, PARAMS));
  }

  /** stored가 없어도 같은 양을 계산해, 걸린 시간으로 가입 여부를 알 수 없게 한다. */
  async verify(password: string, stored: string | undefined): Promise<boolean> {
    const match = PHC.exec(stored ?? this.nobody);
    if (!match) throw new Error('저장된 비밀번호 해시의 형식이 올바르지 않음');
    const [, memory, passes, parallelism, salt = '', hash = ''] = match;
    const expected = Buffer.from(hash, 'base64');
    const params = { memory: Number(memory), passes: Number(passes), parallelism: Number(parallelism) };
    const actual = await this.limited(password, Buffer.from(salt, 'base64'), expected.length, params);
    return timingSafeEqual(actual, expected) && stored !== undefined;
  }

  private async limited(password: string, salt: Buffer, length: number, params: Params): Promise<Buffer> {
    if (this.running < MAX_RUNNING) this.running++;
    else if (this.waiting.length < MAX_WAITING) await new Promise<void>((resolve) => this.waiting.push(resolve));
    else throw new HasherBusy();
    try {
      return await this.derive(password, salt, length, params);
    } finally {
      // 기다리는 요청이 있으면 자리를 그대로 넘긴다.
      const next = this.waiting.shift();
      if (next) next();
      else this.running--;
    }
  }

  protected derive(password: string, salt: Buffer, length: number, params: Params): Promise<Buffer> {
    return argon2Async('argon2id', { message: Buffer.from(password), nonce: salt, tagLength: length, ...params });
  }
}

function format(p: Params, salt: Buffer, hash: Buffer): string {
  const b64 = (b: Buffer) => b.toString('base64').replaceAll('=', '');
  return `$argon2id$v=19$m=${p.memory},t=${p.passes},p=${p.parallelism}$${b64(salt)}$${b64(hash)}`;
}
