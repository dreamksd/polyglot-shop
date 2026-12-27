import { createHash } from 'node:crypto';
import { isIPv4, isIPv6 } from 'node:net';

export interface Rule {
  kind: string;
  key: string;
  limit: number;
  windowMs: number;
}

interface Entry {
  count: number;
  resetAt: number;
}

/** 센 시도. 결과에 따라 되돌릴 수 있다. */
export interface Attempt {
  /** 실패로 볼 수 없는 시도였다. 이번에 센 것을 모두 되돌린다. */
  refund(): void;
}

/**
 * 메모리에만 두는 시도 횟수. 창은 첫 시도부터 시작하고, 재시작하면 초기화된다.
 * 키에는 이메일과 IP가 들어가므로 해시만 보관한다. 길이가 일정해 메모리 사용량도 예측할 수 있다.
 */
export class AttemptLimiter {
  private readonly entries = new Map<string, Entry>();

  constructor(
    private readonly now: () => number,
    private readonly maxEntries = 50_000,
  ) {}

  get size() {
    return this.entries.size;
  }

  /**
   * 모든 규칙에 여유가 있으면 한 번씩 세고, 하나라도 찼으면 세지 않고 undefined를 돌려준다.
   * 결과를 알기 전에 먼저 세므로 동시에 많이 보내도 제한을 넘지 못한다.
   */
  take(rules: Rule[]): Attempt | undefined {
    const now = this.now();
    const live = rules.map((rule) => {
      const id = identify(rule);
      const entry = this.entries.get(id);
      return { rule, id, entry: entry && entry.resetAt > now ? entry : undefined };
    });
    if (live.some(({ rule, entry }) => entry && entry.count >= rule.limit)) return undefined;

    const taken = live.map(({ rule, id, entry }) => {
      entry ??= this.add(id, { count: 0, resetAt: now + rule.windowMs });
      entry.count++;
      return entry;
    });
    return {
      refund: () => {
        for (const entry of taken) entry.count--;
      },
    };
  }

  reset(rule: Rule) {
    this.entries.delete(identify(rule));
  }

  /** 창이 지난 기록을 지운다. */
  purge() {
    const now = this.now();
    for (const [id, entry] of this.entries) if (entry.resetAt <= now) this.entries.delete(id);
  }

  private add(id: string, entry: Entry): Entry {
    this.entries.delete(id); // 다시 넣어야 Map의 순서가 오래된 순이 된다.
    if (this.entries.size >= this.maxEntries) {
      for (const oldest of this.entries.keys()) {
        this.entries.delete(oldest);
        break;
      }
    }
    this.entries.set(id, entry);
    return entry;
  }
}

function identify({ kind, key }: Rule): string {
  return createHash('sha256').update(`${kind}\0${key}`).digest('base64url');
}

/** 같은 사용자로 볼 IP 묶음. IPv6는 한 가입자가 /64 전체를 쓰므로 앞 64비트만 본다. */
export function ipKey(ip: string): string {
  const address = ip.trim().replace(/%.*$/, '');
  if (isIPv4(address)) return address;
  if (!isIPv6(address)) return 'unknown'; // frontend가 항상 올바른 값을 보낸다. 아니면 모두 함께 제한한다.
  // URL이 IPv6를 소문자 16진수의 표준 표기로 바꿔 준다.
  const [head = '', tail] = new URL(`http://[${address}]`).hostname.slice(1, -1).split('::');
  const left = head ? head.split(':') : [];
  const right = tail ? tail.split(':') : [];
  const groups = [...left, ...Array<string>(8 - left.length - right.length).fill('0'), ...right].map((g) => parseInt(g, 16));
  if (groups.slice(0, 5).every((g) => g === 0) && groups[5] === 0xffff) {
    return groups.slice(6).flatMap((g) => [g >> 8, g & 0xff]).join('.');
  }
  return groups.slice(0, 4).map((g) => g.toString(16)).join(':') + '::/64';
}
