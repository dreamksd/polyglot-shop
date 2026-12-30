package shop.order;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static shop.order.Shop.eventually;
import static shop.order.Shop.fails;
import static shop.order.Shop.id;
import static shop.order.Shop.within;

import io.grpc.Status.Code;
import io.grpc.health.v1.HealthCheckResponse.ServingStatus;
import java.sql.SQLException;
import java.time.Duration;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.stream.Stream;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import shop.order.v1.Order;

class OutageTest {
    private interface Step {
        void run() throws Exception;
    }

    private static void survives(Shop shop, Step breakDb, Step restoreDb) throws Exception {
        var user = id();
        shop.cart.add(user, "mug", 1);
        var order = shop.order(user, id(), 12_000);
        assertTrue(Healthcheck.serving(shop.port()));

        breakDb.run();
        eventually("NOT_SERVING", () -> shop.health("") == ServingStatus.NOT_SERVING);
        assertEquals(ServingStatus.NOT_SERVING, shop.health("shop.order.v1.OrderService"));
        assertTrue(!Healthcheck.serving(shop.port()));
        shop.cart.add(user, "mug", 1);
        Stream.<Runnable>of(
                () -> fails(Code.UNAVAILABLE, () -> shop.order(user, id(), 12_000)),
                () -> fails(Code.UNAVAILABLE, () -> shop.get(user, order.getId())),
                () -> fails(Code.UNAVAILABLE, () -> shop.list(user, 0, 0)),
                () -> fails(Code.UNAVAILABLE, () -> shop.bestSellers(0)))
                .map(call -> CompletableFuture.runAsync(() -> within(5000, call)))
                .toList().forEach(CompletableFuture::join);

        restoreDb.run();
        eventually("SERVING", () -> shop.health("") == ServingStatus.SERVING);
        assertEquals(order, shop.get(user, order.getId()));
        shop.order(user, id(), 12_000);
        assertEquals(2, shop.orders());
    }

    @Test
    @DisplayName("DB가 끊겼다 돌아오면 재시작 없이 회복한다")
    void disconnected() throws Exception {
        try (var shop = new Shop()) {
            survives(shop, shop.proxy::stop, shop.proxy::start);
        }
    }

    @Test
    @DisplayName("DB 연결은 있는데 응답이 멈춰도 제때 답하고 회복한다")
    void frozen() throws Exception {
        try (var shop = new Shop()) {
            survives(shop, () -> shop.proxy.frozen = true, () -> shop.proxy.frozen = false);
        }
    }

    @Test
    @DisplayName("주문을 처리하는 도중 DB가 멈추면 5초 안에 UNAVAILABLE이고, 돌아온 뒤 같은 키로 주문은 하나다")
    void frozenMidway() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            var key = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.beforeGet = () -> shop.proxy.frozen = true;
            within(5000, () -> fails(Code.UNAVAILABLE, () -> shop.order(user, key, 12_000)));
            shop.cart.beforeGet = () -> {};
            shop.proxy.frozen = false;
            eventually("SERVING", () -> shop.health("") == ServingStatus.SERVING);
            shop.order(user, key, 12_000);
            assertEquals(1, shop.orders());
        }
    }

    @Test
    @DisplayName("DB가 멈춘 상태에서도 제때 종료한다")
    void stopsWhileFrozen() throws Exception {
        try (var shop = new Shop()) {
            shop.list(id(), 0, 0);
            shop.proxy.frozen = true;
            within(9000, shop::stopApp);
        }
    }

    @Test
    @DisplayName("종료할 때 처리 중인 주문은 끝까지 처리한다")
    void drains() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            var arrived = new CountDownLatch(1);
            shop.cart.beforeGet = () -> {
                arrived.countDown();
                try {
                    Thread.sleep(500);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            };
            var pending = CompletableFuture.supplyAsync(() -> shop.order(user, id(), 12_000));
            arrived.await();
            var stopping = Thread.startVirtualThread(shop::stopServer);
            assertEquals(12_000, pending.get().getTotalKrw());
            stopping.join();
            assertEquals(1, shop.orders());
        }
    }

    @Test
    @DisplayName("늦게 뜬 DB를 기다리고, 기다리는 시간에는 끝이 있다")
    void waitsForDatabase() throws Exception {
        try (var shop = new Shop()) {
            shop.proxy.stop();
            var options = shop.options(Duration.ofHours(1), Duration.ofSeconds(1));
            assertThrows(SQLException.class, () -> App.start(options));
            var starting = CompletableFuture.supplyAsync(() -> {
                try {
                    return App.start(shop.options(Duration.ofHours(1), Duration.ofSeconds(30)));
                } catch (Exception e) {
                    throw new IllegalStateException(e);
                }
            });
            Thread.sleep(1000);
            shop.proxy.start();
            starting.get().close();
        }
    }

    @Test
    @DisplayName("마이그레이션을 여러 번, 동시에 실행해도 결과가 같다")
    void migratesRepeatedly() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            Order order = shop.order(user, id(), 12_000);
            var config = shop.options(Duration.ofHours(1), Duration.ofSeconds(5));
            for (var result : Shop.together(3, _ -> {
                Migrations.apply(config.database(), config.connectTimeout(), config.log());
                return true;
            })) assertTrue(result.get());
            assertEquals(order, shop.get(user, order.getId()));
            assertEquals(Migrations.FILES.size(), shop.number("SELECT count(*) FROM schema_migrations"));
            assertEquals(1, shop.count("마이그레이션 적용"));
        }
    }

    @Test
    @DisplayName("접속 주소를 해석하고, 틀린 주소는 원문을 드러내지 않고 거부한다")
    void parsesDatabaseUrl() {
        var config = DatabaseConfig.parse("postgres://order@postgres:5432/order_db?sslmode=disable", "p@ss:w+rd");
        assertEquals("jdbc:postgresql://postgres:5432/order_db", config.url());
        assertEquals(List.of("order", "p@ss:w+rd", "disable"),
                Stream.of("user", "password", "sslmode").map(config.properties()::getProperty).toList());
        assertEquals("a+b/c", DatabaseConfig.parse("postgres://u:a+b%2Fc@db/x", "").properties().getProperty("password"));
        for (var bad : List.of("", "postgres://db/x", "http://u:secret@db/x", "postgres://u:sec ret@db/x", "postgres://u:secret@db", "postgres://u:secret@db/x?user=" + UUID.randomUUID())) {
            var error = assertThrows(IllegalArgumentException.class, () -> DatabaseConfig.parse(bad, ""));
            assertTrue(!error.getMessage().contains("sec") && error.getCause() == null, error.getMessage());
        }
    }
}
