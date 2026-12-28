package shop.order;

import java.io.IOException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URI;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

/** 서비스와 PostgreSQL 사이에서 연결을 끊거나 응답을 멈추는 프록시 */
final class DbProxy implements AutoCloseable {
    /** true면 연결은 그대로 두고 아무것도 전하지 않는다. */
    volatile boolean frozen;
    final String url;
    private final URI target;
    private final int port;
    private final Set<Socket> sockets = ConcurrentHashMap.newKeySet();
    private ServerSocket listener;

    DbProxy(String databaseUrl) throws IOException {
        target = URI.create(databaseUrl);
        start(0);
        port = listener.getLocalPort();
        url = databaseUrl.replace("@" + target.getHost() + ":" + target.getPort(), "@127.0.0.1:" + port);
    }

    void start() throws IOException {
        start(port);
    }

    private void start(int port) throws IOException {
        var server = new ServerSocket();
        server.setReuseAddress(true);
        server.bind(new java.net.InetSocketAddress(InetAddress.getLoopbackAddress(), port));
        listener = server;
        Thread.startVirtualThread(() -> {
            while (!server.isClosed()) {
                try {
                    var client = server.accept();
                    sockets.add(client);
                    var database = new Socket(target.getHost(), target.getPort());
                    sockets.add(database);
                    pipe(client, database);
                    pipe(database, client);
                } catch (IOException e) {
                    // 멈췄거나 DB에 닿지 못했다.
                }
            }
        });
    }

    private void pipe(Socket from, Socket to) {
        Thread.startVirtualThread(() -> {
            var buffer = new byte[8192];
            try (from; to) {
                for (int n; (n = from.getInputStream().read(buffer)) > 0; ) {
                    while (frozen) Thread.sleep(20);
                    to.getOutputStream().write(buffer, 0, n);
                }
            } catch (IOException | InterruptedException e) {
                // 끊겼다.
            } finally {
                sockets.remove(from);
                sockets.remove(to);
            }
        });
    }

    void stop() throws IOException {
        listener.close();
        for (var socket : sockets) socket.close();
    }

    @Override
    public void close() throws IOException {
        frozen = false;
        stop();
    }
}
