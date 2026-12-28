package shop.order;

import io.grpc.Server;
import io.grpc.ServerInterceptors;
import io.grpc.health.v1.HealthCheckResponse.ServingStatus;
import io.grpc.netty.shaded.io.grpc.netty.NettyServerBuilder;
import io.grpc.protobuf.services.HealthStatusManager;
import java.io.IOException;
import java.sql.SQLException;
import java.time.Duration;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import shop.order.v1.OrderServiceGrpc;

/** 서비스 전체의 시작과 종료 */
final class App implements AutoCloseable {
    private static final Duration PROBE_INTERVAL = Duration.ofSeconds(1);
    // 세 값의 합이 종료 제한 10초보다 작아야 한다.
    private static final Duration DRAIN_TIMEOUT = Duration.ofSeconds(5);
    private static final Duration CLOSE_TIMEOUT = Duration.ofSeconds(1);
    private static final Duration TELEMETRY_TIMEOUT = Duration.ofSeconds(3);
    // 요청에는 UUID와 숫자 몇 개만 들어 있다.
    private static final int MAX_REQUEST_BYTES = 16 * 1024;

    /**
     * port가 0이면 빈 포트를 쓴다. connectTimeout은 시작할 때 DB를 기다리는 최대 시간이고, env에서는 OTEL_* 값만
     * 읽는다.
     */
    record Options(DatabaseConfig database, String cartAddr, String catalogAddr, int port, String version,
            Duration connectTimeout, Duration retryInterval, Map<String, String> env, Log log) {}

    private final Log log;
    private final Telemetry telemetry;
    private final Database db;
    private final Database.Probe probe;
    private final Backends backends;
    private final CartClearer clearer;
    private final HealthStatusManager health = new HealthStatusManager();
    private final ExecutorService requests = Executors.newVirtualThreadPerTaskExecutor();
    private final ScheduledExecutorService background = Executors.newScheduledThreadPool(2, Thread.ofPlatform().name("background-", 0).daemon().factory());
    private final Server server;
    private boolean serving;

    static App start(Options options) throws SQLException, IOException, InterruptedException {
        Migrations.apply(options.database(), options.connectTimeout(), options.log());
        var app = new App(options);
        try {
            app.backends.warmUp();
            app.server.start();
        } catch (IOException | InterruptedException e) {
            app.close();
            throw e;
        }
        app.repeat("DB 상태 확인", PROBE_INTERVAL, app::checkDatabase);
        app.repeat("장바구니 비우기 재시도", options.retryInterval(), app.clearer::sweep);
        options.log().info("서비스 시작", "port", app.port(), "version", options.version());
        return app;
    }

    private App(Options options) {
        log = options.log();
        telemetry = Telemetry.create(options.env(), options.version());
        db = new Database(options.database(), telemetry);
        probe = new Database.Probe(options.database());
        backends = new Backends(options.cartAddr(), options.catalogAddr(), telemetry);
        clearer = new CartClearer(db, backends, telemetry, log);
        setHealth(ServingStatus.NOT_SERVING);
        // 상태 확인은 추적과 지표를 채우지 않도록 계측하지 않는다.
        server = NettyServerBuilder.forPort(options.port())
                .executor(requests)
                .maxInboundMessageSize(MAX_REQUEST_BYTES)
                .addService(ServerInterceptors.intercept(new Orders(db, backends, clearer, telemetry, log), Rpc.server(telemetry, log)))
                .addService(health.getHealthService())
                .build();
    }

    int port() {
        return server.getPort();
    }

    /** DB에 닿는지 확인해 health에 반영한다. cart와 productcatalog는 보지 않는다. */
    private void checkDatabase() {
        SQLException error = null;
        try {
            probe.ping();
        } catch (SQLException e) {
            error = e;
        }
        if (serving == (error == null)) return;
        serving = error == null;
        setHealth(serving ? ServingStatus.SERVING : ServingStatus.NOT_SERVING);
        if (serving) log.info("DB 연결됨");
        else log.error("DB 연결 끊김", "error", Log.describe(error));
    }

    private void setHealth(ServingStatus status) {
        health.setStatus(HealthStatusManager.SERVICE_NAME_ALL_SERVICES, status);
        health.setStatus(OrderServiceGrpc.SERVICE_NAME, status);
    }

    /** 바로 한 번 실행하고, 끝날 때마다 간격을 두고 되풀이한다. */
    private void repeat(String what, Duration interval, Runnable task) {
        background.scheduleWithFixedDelay(() -> {
            try {
                task.run();
            } catch (RuntimeException e) { // 예외가 나가면 더는 실행되지 않는다.
                if (!background.isShutdown()) log.warn(what + " 실패", "error", Log.describe(e));
            }
        }, 0, interval.toMillis(), TimeUnit.MILLISECONDS);
    }

    @Override
    public void close() {
        log.info("종료 시작");
        health.enterTerminalState();
        background.shutdown();
        server.shutdown();
        try {
            // 처리 중인 요청을 기다리고, 시간이 지나면 끊는다.
            if (!server.awaitTermination(DRAIN_TIMEOUT.toMillis(), TimeUnit.MILLISECONDS)) server.shutdownNow();
            background.shutdownNow();
            var closing = Thread.ofPlatform().daemon().start(() -> {
                backends.close();
                db.close();
                probe.close();
            });
            closing.join(CLOSE_TIMEOUT);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        requests.shutdownNow();
        telemetry.close(TELEMETRY_TIMEOUT);
        log.info("종료 완료");
    }
}
