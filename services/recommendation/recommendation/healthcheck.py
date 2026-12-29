"""gRPC 라이브러리 없이 grpc.health.v1.Health/Check를 부른다."""

import socket
import time

TIMEOUT_SECONDS = 2
DATA, HEADERS, SETTINGS = 0, 1, 4
END_STREAM, END_HEADERS = 1, 4
# gRPC 프레임: 압축 여부 1바이트, 길이 4바이트, 본문.
EMPTY_REQUEST = bytes(5)
SERVING = b"\0\0\0\0\2\x08\x01"  # HealthCheckResponse{status: SERVING}


def _frame(kind: int, flags: int, stream: int, payload: bytes = b"") -> bytes:
    return len(payload).to_bytes(3) + bytes((kind, flags)) + stream.to_bytes(4) + payload


def _text(value: bytes) -> bytes:
    return bytes((len(value),)) + value


# HPACK(RFC 7541). 앞의 숫자는 정적 표의 번호다.
_REQUEST_HEADERS = (
    b"\x83"  # :method: POST
    b"\x86"  # :scheme: http
    b"\x04" + _text(b"/grpc.health.v1.Health/Check")  # :path
    + b"\x01" + _text(b"127.0.0.1")  # :authority
    + b"\x0f\x10" + _text(b"application/grpc")  # content-type
    + b"\x00" + _text(b"te") + _text(b"trailers")
)
_REQUEST = (
    b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    + _frame(SETTINGS, 0, 0)
    + _frame(HEADERS, END_HEADERS, 1, _REQUEST_HEADERS)
    + _frame(DATA, END_STREAM, 1, EMPTY_REQUEST)
)


def healthcheck(port: int) -> bool:
    deadline = time.monotonic() + TIMEOUT_SECONDS
    try:
        with socket.create_connection(("127.0.0.1", port), TIMEOUT_SECONDS) as connection:

            def read(size: int) -> bytes:
                data = b""
                while len(data) < size:
                    connection.settimeout(max(deadline - time.monotonic(), 0.001))
                    chunk = connection.recv(size - len(data))
                    if not chunk:
                        raise ConnectionError("응답이 끝나기 전에 연결이 끊김")
                    data += chunk
                return data

            connection.sendall(_REQUEST)
            body = b""
            while True:
                head = read(9)
                payload = read(int.from_bytes(head[:3]))
                kind, flags, stream = head[3], head[4], int.from_bytes(head[5:])
                if stream != 1:
                    continue
                if kind == DATA:
                    body += payload
                if flags & END_STREAM or kind not in (DATA, HEADERS):
                    return body == SERVING
    except OSError:
        return False
