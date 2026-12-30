package shop.order;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.grpc.ManagedChannel;
import io.grpc.Metadata;
import io.grpc.Status;
import io.grpc.StatusRuntimeException;
import io.grpc.health.v1.HealthCheckRequest;
import io.grpc.health.v1.HealthCheckResponse.ServingStatus;
import io.grpc.health.v1.HealthGrpc;
import io.grpc.netty.shaded.io.grpc.netty.NettyChannelBuilder;
import io.grpc.stub.MetadataUtils;
import java.sql.Connection;
import java.sql.SQLException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Queue;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.regex.Pattern;
import shop.order.v1.CreateOrderRequest;
import shop.order.v1.GetOrderRequest;
import shop.order.v1.ListBestSellersRequest;
import shop.order.v1.ListOrdersRequest;
import shop.order.v1.ListOrdersResponse;
import shop.order.v1.Order;
import shop.order.v1.OrderServiceGrpc;

/** 테스트 하나가 쓰는 빈 DB, 가짜 cart와 catalog, 실행 중인 주문 서비스 */
final class Shop implements AutoCloseable {
    interface Check {
        boolean ok() throws Exception;
    }

    private static final String ADMIN_URL = System.getenv("TEST_DATABASE_URL");
    private static final Duration NO_RETRY = Duration.ofHours(1);

    final FakeCart cart = new FakeCart();
    final FakeCatalog catalog = new FakeCatalog();
    final Queue<String> logs = new ConcurrentLinkedQueue<>();
    final DbProxy proxy;
    private final String database = "t_" + UUID.randomUUID().toString().replace("-", "");
    private final Map<String, String> env;
    private volatile App app;
    private ManagedChannel channel;

    Shop() throws Exception {
        this(NO_RETRY, Map.of());
    }

    Shop(Duration retryInterval, Map<String, String> env) throws Exception {
        this.env = env;
        admin("CREATE DATABASE " + database);
        proxy = new DbProxy(ADMIN_URL.replaceFirst("/postgres\\?", "/" + database + "?"));
        start(retryInterval);
    }

    void start(Duration retryInterval) throws Exception {
        app = App.start(options(retryInterval, Duration.ofSeconds(30)));
        channel = NettyChannelBuilder.forAddress("127.0.0.1", app.port()).usePlaintext().build();
        eventually("SERVING", () -> health("") == ServingStatus.SERVING);
    }

    App.Options options(Duration retryInterval, Duration connectTimeout) {
        return new App.Options(DatabaseConfig.parse(proxy.url, ""), cart.address(), catalog.address(), 0, "test-sha",
                connectTimeout, retryInterval, env, new Log(logs::add, Telemetry.serviceName(env)));
    }

    int port() {
        return app.port();
    }

    /** 연결된 클라이언트를 두고 서비스만 종료한다. */
    void stopServer() {
        app.close();
        app = null;
    }

    void stopApp() {
        if (app != null) app.close();
        app = null;
        channel.shutdownNow();
    }

    @Override
    public void close() throws Exception {
        stopApp();
        cart.close();
        catalog.close();
        proxy.close();
        admin("DROP DATABASE " + database + " WITH (FORCE)");
        var field = Pattern.compile("^\\{\"time\":\"[^\"]+\",\"level\":\"(INFO|WARN|ERROR)\",\"msg\":\"[^\"]+\",\"service\":\"order\".*}\n$");
        for (var line : logs) assertTrue(field.matcher(line).matches(), line);
    }

    // --- 요청

    private OrderServiceGrpc.OrderServiceBlockingStub stub(long timeoutMs) {
        return OrderServiceGrpc.newBlockingStub(channel).withDeadlineAfter(timeoutMs, TimeUnit.MILLISECONDS);
    }

    static String id() {
        return UUID.randomUUID().toString();
    }

    Order order(String user, String key, long total) {
        return order(user, key, total, 10_000);
    }

    Order order(String user, String key, long total, long timeoutMs) {
        return stub(timeoutMs).createOrder(request(user, key, total));
    }

    Order orderWith(Metadata headers, String user, String key, long total) {
        return stub(10_000).withInterceptors(MetadataUtils.newAttachHeadersInterceptor(headers)).createOrder(request(user, key, total));
    }

    private static CreateOrderRequest request(String user, String key, long total) {
        return CreateOrderRequest.newBuilder().setUserId(user).setIdempotencyKey(key).setExpectedTotalKrw(total).build();
    }

    Order get(String user, String order) {
        return stub(10_000).getOrder(GetOrderRequest.newBuilder().setUserId(user).setOrderId(order).build());
    }

    ListOrdersResponse list(String user, int limit, int offset) {
        return stub(10_000).listOrders(ListOrdersRequest.newBuilder().setUserId(user).setLimit(limit).setOffset(offset).build());
    }

    List<String> bestSellers(int limit) {
        return stub(10_000).listBestSellers(ListBestSellersRequest.newBuilder().setLimit(limit).build()).getProductIdsList();
    }

    ServingStatus health(String service) {
        try {
            return HealthGrpc.newBlockingStub(channel).withDeadlineAfter(2, TimeUnit.SECONDS)
                    .check(HealthCheckRequest.newBuilder().setService(service).build()).getStatus();
        } catch (StatusRuntimeException e) {
            return ServingStatus.UNKNOWN;
        }
    }

    // --- 확인

    private static final Pattern INTERNALS = Pattern.compile("[A-Za-z]{3}|\\d");

    /** 오류 코드를 확인하고 문구를 돌려준다. 문구에는 내부 정보가 없어야 한다. */
    static String fails(Status.Code code, Callable<?> call) {
        var status = assertThrows(StatusRuntimeException.class, call::call).getStatus();
        assertEquals(code, status.getCode(), status.toString());
        assertFalse(INTERNALS.matcher(status.getDescription()).find(), "내부 오류를 노출함: " + status);
        return status.getDescription();
    }

    static void within(long ms, Runnable work) {
        long begin = System.nanoTime();
        work.run();
        long took = (System.nanoTime() - begin) / 1_000_000;
        assertTrue(took < ms, took + "ms 걸림. 제한 " + ms + "ms");
    }

    static void eventually(String what, Check check) throws Exception {
        long deadline = System.nanoTime() + Duration.ofSeconds(15).toNanos();
        while (!check.ok()) {
            assertTrue(System.nanoTime() < deadline, what + ": 15초 안에 되지 않음");
            Thread.sleep(30);
        }
    }

    interface Numbered<T> {
        T run(int n) throws Exception;
    }

    /** n개를 한꺼번에 시작해 끝날 때까지 기다린다. */
    static <T> List<Future<T>> together(int n, Numbered<T> work) throws InterruptedException {
        var gate = new CountDownLatch(1);
        var results = new ArrayList<Future<T>>();
        try (var executor = Executors.newVirtualThreadPerTaskExecutor()) {
            for (int i = 0; i < n; i++) {
                int number = i;
                results.add(executor.submit(() -> {
                    gate.await();
                    return work.run(number);
                }));
            }
            gate.countDown();
        }
        return results;
    }

    long count(String logText) {
        return logs.stream().filter(line -> line.contains(logText)).count();
    }

    // --- DB

    Connection connect() throws SQLException {
        return DatabaseConfig.parse(ADMIN_URL.replaceFirst("/postgres\\?", "/" + database + "?"), "").connect(5, 30);
    }

    void sql(String statement) throws SQLException {
        try (var connection = connect(); var s = connection.createStatement()) {
            s.execute(statement);
        }
    }

    long number(String query) throws SQLException {
        try (var connection = connect(); var s = connection.createStatement(); var rows = s.executeQuery(query)) {
            rows.next();
            return rows.getLong(1);
        }
    }

    long orders() throws SQLException {
        return number("SELECT count(*) FROM orders");
    }

    long notCleared() throws SQLException {
        return number("SELECT count(*) FROM orders WHERE cart_cleared_at IS NULL");
    }

    private static void admin(String statement) throws SQLException {
        try (var connection = DatabaseConfig.parse(ADMIN_URL, "").connect(5, 30); var s = connection.createStatement()) {
            s.execute(statement);
        }
    }
}
