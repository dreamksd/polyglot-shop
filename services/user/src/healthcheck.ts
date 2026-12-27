import http2 from 'node:http2';

const TIMEOUT_MS = 2000;
// gRPC 프레임: 압축 여부 1바이트, 길이 4바이트, 본문.
const EMPTY_REQUEST = Buffer.alloc(5);
const SERVING = Buffer.from([0, 0, 0, 0, 2, 0x08, 0x01]); // HealthCheckResponse{status: SERVING}

/**
 * 실행 중인 서비스의 grpc.health.v1.Health/Check가 SERVING인지 확인한다.
 * 서비스와 같은 컨테이너의 메모리를 쓰며 자주 실행되므로 gRPC 라이브러리를 불러오지 않는다.
 */
export function healthcheck(port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const session = http2.connect(`http://127.0.0.1:${port}`);
    const finish = (ok: boolean) => {
      clearTimeout(timer);
      session.destroy();
      resolve(ok);
    };
    const timer = setTimeout(() => finish(false), TIMEOUT_MS);
    session.on('error', () => finish(false));
    const request = session.request({
      ':method': 'POST',
      ':path': '/grpc.health.v1.Health/Check',
      'content-type': 'application/grpc',
      te: 'trailers',
    });
    const chunks: Buffer[] = [];
    request.on('data', (chunk: Buffer) => chunks.push(chunk));
    request.on('error', () => finish(false));
    request.on('end', () => finish(Buffer.concat(chunks).equals(SERVING)));
    request.end(EMPTY_REQUEST);
  });
}
