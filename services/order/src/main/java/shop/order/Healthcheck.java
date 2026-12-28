package shop.order;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/**
 * 실행 중인 서비스의 grpc.health.v1.Health/Check가 SERVING인지 확인한다.
 *
 * <p>서비스와 같은 컨테이너의 메모리와 CPU를 쓰며 자주 실행되므로 gRPC 라이브러리를 불러오지 않고, 필요한 HTTP/2
 * 프레임만 직접 주고받는다.
 */
final class Healthcheck {
    private static final int TIMEOUT_MS = 2000;
    private static final int DATA = 0, HEADERS = 1, RST_STREAM = 3, SETTINGS = 4, GOAWAY = 7;
    private static final int END_STREAM = 0x1, END_HEADERS = 0x4;
    // gRPC 프레임: 압축 여부 1바이트, 길이 4바이트, 본문 HealthCheckResponse{status: SERVING}
    private static final byte[] SERVING = {0, 0, 0, 0, 2, 0x08, 0x01};

    private Healthcheck() {}

    static boolean serving(int port) {
        try (var socket = new Socket()) {
            long deadline = System.nanoTime() + TIMEOUT_MS * 1_000_000L;
            socket.connect(new InetSocketAddress("127.0.0.1", port), TIMEOUT_MS);
            socket.setSoTimeout(TIMEOUT_MS);
            socket.getOutputStream().write(request());
            var in = new DataInputStream(socket.getInputStream());
            var body = new ByteArrayOutputStream();
            while (System.nanoTime() < deadline) {
                int length = in.readUnsignedByte() << 16 | in.readUnsignedShort();
                int type = in.readUnsignedByte();
                int flags = in.readUnsignedByte();
                in.readInt(); // 스트림 번호. 요청이 하나뿐이다.
                var payload = in.readNBytes(length);
                if (type == DATA) body.write(payload);
                boolean end = (type == DATA || type == HEADERS) && (flags & END_STREAM) != 0;
                if (end || type == RST_STREAM || type == GOAWAY) break;
            }
            return Arrays.equals(body.toByteArray(), SERVING);
        } catch (IOException e) {
            return false;
        }
    }

    private static byte[] request() throws IOException {
        var headers = new ByteArrayOutputStream();
        headers.write(0x83); // :method: POST (HPACK 정적 표)
        headers.write(0x86); // :scheme: http
        headers.write(0x04); // :path
        text(headers, "/grpc.health.v1.Health/Check");
        headers.write(0x01); // :authority
        text(headers, "localhost");
        headers.write(0x0f); // content-type (정적 표 31번 = 15 + 16)
        headers.write(0x10);
        text(headers, "application/grpc");
        headers.write(0x00); // 정적 표에 없는 이름
        text(headers, "te");
        text(headers, "trailers");

        var out = new ByteArrayOutputStream();
        out.write("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".getBytes(StandardCharsets.US_ASCII));
        frame(out, SETTINGS, 0, 0, new byte[0]);
        frame(out, HEADERS, END_HEADERS, 1, headers.toByteArray());
        frame(out, DATA, END_STREAM, 1, new byte[5]); // 빈 HealthCheckRequest
        return out.toByteArray();
    }

    private static void text(ByteArrayOutputStream out, String value) throws IOException {
        out.write(value.length());
        out.write(value.getBytes(StandardCharsets.US_ASCII));
    }

    private static void frame(ByteArrayOutputStream out, int type, int flags, int stream, byte[] payload) throws IOException {
        out.write(new byte[] {0, 0, (byte) payload.length, (byte) type, (byte) flags, 0, 0, 0, (byte) stream});
        out.write(payload);
    }
}
