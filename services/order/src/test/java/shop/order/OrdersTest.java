package shop.order;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static shop.order.Shop.eventually;
import static shop.order.Shop.fails;
import static shop.order.Shop.id;
import static shop.order.Shop.together;
import static shop.order.Shop.within;

import io.grpc.Status.Code;
import io.grpc.StatusRuntimeException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutionException;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;
import shop.order.v1.Order;
import shop.order.v1.OrderItem;
import shop.order.v1.OrderStatus;

class OrdersTest {
    private static final Duration FAST_RETRY = Duration.ofMillis(200);

    private static OrderItem item(String id, String name, long price, int quantity) {
        return OrderItem.newBuilder().setProductId(id).setName(name).setUnitPriceKrw(price).setQuantity(quantity).build();
    }

    @Test
    @DisplayName("주문 당시의 이름, 단가, 수량, 합계를 담긴 순서대로 저장하고 이후 상품이 바뀌어도 그대로다")
    void keepsOrderedValues() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 2);
            shop.cart.add(user, "bag", 1);
            long before = System.currentTimeMillis() / 1000;
            var order = shop.order(user, id(), 63_000);
            assertEquals(OrderStatus.ORDER_STATUS_PLACED, order.getStatus());
            assertEquals(List.of(item("mug", "머그 \"흰색\"", 12_000, 2), item("bag", "가방", 39_000, 1)), order.getItemsList());
            assertEquals(63_000, order.getTotalKrw());
            assertTrue(Math.abs(order.getCreatedAtUnix() - before) <= 5);
            assertEquals(Map.of(), shop.cart.contents(user));
            assertEquals(0, shop.notCleared());

            shop.catalog.put("mug", "새 이름", 1);
            shop.catalog.remove("bag");
            assertEquals(order, shop.get(user, order.getId()));
            assertEquals(List.of(order), shop.list(user, 0, 0).getOrdersList());
        }
    }

    @Test
    @DisplayName("같은 키는 순서대로 보내도 처음 주문을 돌려주고 cart와 catalog를 부르지 않는다")
    void replaysSequentially() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            var key = id();
            shop.cart.add(user, "mug", 1);
            var first = shop.order(user, key, 12_000);
            shop.cart.add(user, "mug", 5);
            shop.cart.get = FakeCart.Mode.FAIL;
            shop.catalog.mode = FakeCart.Mode.FAIL;
            int calls = shop.cart.gets.get() + shop.cart.removes.get() + shop.catalog.calls.get();
            for (int i = 0; i < 10; i++) assertEquals(first, shop.order(user, key.toUpperCase(), 60_000));
            assertEquals(calls, shop.cart.gets.get() + shop.cart.removes.get() + shop.catalog.calls.get());
            assertEquals(1, shop.orders());
            assertEquals(Map.of("mug", 5), shop.cart.contents(user));
        }
    }

    @Test
    @DisplayName("같은 키를 동시에 10번 보내도 주문은 하나이고 ID가 모두 같다")
    void replaysConcurrently() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            var key = id();
            shop.cart.add(user, "mug", 1);
            var ids = new HashSet<String>();
            for (var result : together(10, _ -> shop.order(user, key, 12_000))) ids.add(result.get().getId());
            assertEquals(1, ids.size());
            assertEquals(1, shop.orders());
        }
    }

    @Test
    @DisplayName("같은 키라도 사용자가 다르면 다른 주문이다")
    void keysBelongToUser() throws Exception {
        try (var shop = new Shop()) {
            var key = id();
            var users = List.of(id(), id());
            for (var user : users) shop.cart.add(user, "mug", 1);
            assertTrue(!shop.order(users.get(0), key, 12_000).getId().equals(shop.order(users.get(1), key, 12_000).getId()));
        }
    }

    private static int succeededWithDifferentKeys(Shop shop, String user) throws Exception {
        int created = 0;
        for (var result : together(10, _ -> shop.order(user, id(), 12_000))) {
            try {
                result.get();
                created++;
            } catch (ExecutionException e) {
                assertEquals(Code.FAILED_PRECONDITION, ((StatusRuntimeException) e.getCause()).getStatus().getCode());
            }
        }
        return created;
    }

    @Test
    @DisplayName("다른 키로 동시에 10번 보내도 같은 장바구니로는 하나만 주문된다")
    void differentKeysConcurrently() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            assertEquals(1, succeededWithDifferentKeys(shop, user));
            assertEquals(1, shop.orders());
        }
    }

    @Test
    @DisplayName("합계가 다르면 ABORTED, 빈 장바구니와 없는 상품은 FAILED_PRECONDITION이고 저장하지 않는다")
    void rejections() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            fails(Code.FAILED_PRECONDITION, () -> shop.order(user, id(), 0));
            shop.cart.add(user, "mug", 1);
            for (long wrong : List.of(0L, 11_999L, 12_001L)) fails(Code.ABORTED, () -> shop.order(user, id(), wrong));
            shop.catalog.put("mug", "머그", 13_000);
            fails(Code.ABORTED, () -> shop.order(user, id(), 12_000));
            shop.cart.add(user, "gone", 1);
            fails(Code.FAILED_PRECONDITION, () -> shop.order(user, id(), 13_000));
            assertEquals(0, shop.orders());
            assertEquals(Map.of("mug", 1, "gone", 1), shop.cart.contents(user));
        }
    }

    @Test
    @DisplayName("형식이 틀린 요청은 INVALID_ARGUMENT")
    void invalidRequests() throws Exception {
        try (var shop = new Shop()) {
            int calls = shop.cart.gets.get();
            for (var bad : List.of("", "1-1-1-1-1", id() + "0", "{" + id() + "}", "g" + id().substring(1))) {
                fails(Code.INVALID_ARGUMENT, () -> shop.order(bad, id(), 1));
                fails(Code.INVALID_ARGUMENT, () -> shop.order(id(), bad, 1));
                fails(Code.INVALID_ARGUMENT, () -> shop.get(bad, id()));
                fails(Code.INVALID_ARGUMENT, () -> shop.get(id(), bad));
                fails(Code.INVALID_ARGUMENT, () -> shop.list(bad, 0, 0));
            }
            fails(Code.INVALID_ARGUMENT, () -> shop.order(id(), id(), -1));
            fails(Code.INVALID_ARGUMENT, () -> shop.list(id(), 101, 0));
            fails(Code.INVALID_ARGUMENT, () -> shop.list(id(), -1, 0));
            fails(Code.INVALID_ARGUMENT, () -> shop.list(id(), 0, -1));
            assertEquals(calls, shop.cart.gets.get());
        }
    }

    @Test
    @DisplayName("다른 사용자의 주문과 없는 주문은 구분되지 않는다")
    void hidesOthersOrders() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            var order = shop.order(user, id(), 12_000);
            assertEquals(fails(Code.NOT_FOUND, () -> shop.get(user, id())), fails(Code.NOT_FOUND, () -> shop.get(id(), order.getId())));
            assertEquals(0, shop.list(id(), 0, 0).getTotal());
        }
    }

    @Test
    @DisplayName("목록은 최신순이고 limit, offset, total이 맞는다")
    void lists() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            var newestFirst = new ArrayList<Order>();
            for (int i = 0; i < 22; i++) {
                shop.cart.add(user, "bag", 1);
                shop.cart.add(user, "mug", 1);
                newestFirst.addFirst(shop.order(user, id(), 51_000));
            }
            var first = shop.list(user, 0, 0);
            assertEquals(newestFirst.subList(0, 20), first.getOrdersList());
            assertEquals(22, first.getTotal());
            assertEquals(newestFirst.subList(5, 8), shop.list(user, 3, 5).getOrdersList());
            assertEquals(newestFirst, shop.list(user, 100, 0).getOrdersList());
            var beyond = shop.list(user, 10, 22);
            assertEquals(0, beyond.getOrdersCount());
            assertEquals(22, beyond.getTotal());
        }
    }

    /** 상품마다 주문 하나를 만든다. sales는 (상품, 수량) 목록이다. */
    private static void sell(Shop shop, String age, String sales) throws Exception {
        shop.sql("""
                WITH sold AS (SELECT gen_random_uuid() AS id, product_id, quantity FROM (%s) s (product_id, quantity)),
                created AS (
                    INSERT INTO orders (id, user_id, idempotency_key, status, total_krw, created_at)
                    SELECT id, gen_random_uuid(), gen_random_uuid(), 'PLACED', 0, now() - interval '%s' FROM sold
                )
                INSERT INTO order_items (order_id, position, product_id, name, unit_price_krw, quantity)
                SELECT id, 1, product_id, product_id, 0, quantity FROM sold""".formatted(sales, age));
    }

    @Test
    @DisplayName("인기 상품은 최근 30일 판매 수량이 많은 순서이고, 같으면 상품 ID 순서다")
    void bestSellers() throws Exception {
        try (var shop = new Shop()) {
            assertEquals(List.of(), shop.bestSellers(0));
            sell(shop, "30 days 1 minute", "VALUES ('old', 100), ('mug', 100)");
            assertEquals(List.of(), shop.bestSellers(0));
            sell(shop, "29 days 23 hours 59 minutes", "VALUES ('mug', 2), ('cup', 5), ('bag', 5)");
            sell(shop, "1 minute", "VALUES ('mug', 2), ('mug', 2), ('pen', 1)");
            assertEquals(List.of("mug", "bag", "cup", "pen"), shop.bestSellers(0));
            assertEquals(List.of("mug", "bag"), shop.bestSellers(2));
        }
    }

    @Test
    @DisplayName("인기 상품 수는 기본 20개, 최대 100개이고 벗어나면 INVALID_ARGUMENT")
    void bestSellersLimit() throws Exception {
        try (var shop = new Shop()) {
            sell(shop, "1 day", "SELECT 'p' || n, 1 FROM generate_series(100, 200) n");
            assertEquals(20, shop.bestSellers(0).size());
            assertEquals(100, shop.bestSellers(100).size());
            for (int bad : List.of(-1, 101)) fails(Code.INVALID_ARGUMENT, () -> shop.bestSellers(bad));
        }
    }

    @Test
    @DisplayName("주문하는 사이 담은 상품은 장바구니에 남는다")
    void keepsItemsAddedMeanwhile() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.remove = FakeCart.Mode.FAIL;
            shop.order(user, id(), 12_000);
            shop.cart.add(user, "mug", 2);
            shop.cart.add(user, "bag", 1);
            shop.cart.remove = FakeCart.Mode.OK;
            // 앞 주문의 상품을 먼저 빼고, 새로 담은 것만 주문한다.
            assertEquals(63_000, shop.order(user, id(), 63_000).getTotalKrw());
        }
    }

    @Test
    @DisplayName("비우기가 실패해도 주문은 성공하고 이후 재시도로 비워진다")
    void retriesClearing() throws Exception {
        try (var shop = new Shop(FAST_RETRY, Map.of())) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.remove = FakeCart.Mode.FAIL;
            var order = shop.order(user, id(), 12_000);
            eventually("재시도 실패 로그", () -> shop.count("장바구니를 비우지 못함") >= 2);
            assertTrue(shop.logs.stream().anyMatch(l -> l.contains("\"WARN\"") && l.contains(order.getId())));
            assertEquals(1, shop.notCleared());
            shop.cart.remove = FakeCart.Mode.OK;
            eventually("비워짐", () -> shop.notCleared() == 0);
            assertEquals(Map.of(), shop.cart.contents(user));
        }
    }

    @Test
    @DisplayName("비우지 못한 채 새 키로 주문하면 먼저 비운다. 비우지 못하면 UNAVAILABLE이다")
    void clearsBeforeNextOrder() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.remove = FakeCart.Mode.FAIL;
            shop.order(user, id(), 12_000);
            fails(Code.UNAVAILABLE, () -> shop.order(user, id(), 12_000));
            shop.cart.remove = FakeCart.Mode.OK;
            fails(Code.FAILED_PRECONDITION, () -> shop.order(user, id(), 12_000));
            assertEquals(1, shop.orders());
            assertEquals(0, shop.notCleared(), "주문하지 않아도 비웠다는 표시는 남아야 함");
        }
    }

    @Test
    @DisplayName("프로세스를 다시 시작해도 재시도가 이어진다")
    void retriesAfterRestart() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.remove = FakeCart.Mode.FAIL;
            shop.order(user, id(), 12_000);
            shop.stopApp();
            shop.cart.remove = FakeCart.Mode.OK;
            shop.start(FAST_RETRY);
            eventually("비워짐", () -> shop.notCleared() == 0);
            assertEquals(Map.of(), shop.cart.contents(user));
        }
    }

    @Test
    @DisplayName("24시간이 지난 주문은 ERROR를 한 번 남기고 재시도하지 않는다")
    void givesUpAfterADay() throws Exception {
        try (var shop = new Shop()) {
            var users = List.of(id(), id());
            shop.cart.remove = FakeCart.Mode.FAIL;
            for (var user : users) {
                shop.cart.add(user, "mug", 1);
                shop.order(user, id(), 12_000);
            }
            shop.sql("UPDATE orders SET created_at = now() - interval '24 hours 1 minute' WHERE user_id = '" + users.get(0) + "'");
            shop.sql("UPDATE orders SET created_at = now() - interval '23 hours 59 minutes' WHERE user_id = '" + users.get(1) + "'");
            shop.stopApp();
            shop.cart.remove = FakeCart.Mode.OK;
            shop.start(FAST_RETRY);
            eventually("비워짐", () -> shop.notCleared() == 1);
            Thread.sleep(1000);
            assertEquals(1, shop.notCleared());
            assertEquals(Map.of("mug", 1), shop.cart.contents(users.get(0)));
            assertEquals(1, shop.logs.stream().filter(l -> l.contains("\"ERROR\"") && l.contains("포기")).count());
            // 다음 주문 전에는 여전히 먼저 비운다.
            fails(Code.FAILED_PRECONDITION, () -> shop.order(users.get(0), id(), 12_000));
        }
    }

    @Test
    @DisplayName("cart나 catalog가 멈추거나 실패하면 5초 안에 UNAVAILABLE이고 저장하지 않으며, 돌아오면 바로 주문된다")
    void backendsDown() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            for (var mode : List.of(FakeCart.Mode.HANG, FakeCart.Mode.FAIL)) {
                shop.cart.get = mode;
                within(5000, () -> fails(Code.UNAVAILABLE, () -> shop.order(user, id(), 12_000)));
                shop.cart.get = FakeCart.Mode.OK;
                shop.catalog.mode = mode;
                within(5000, () -> fails(Code.UNAVAILABLE, () -> shop.order(user, id(), 12_000)));
                shop.catalog.mode = FakeCart.Mode.OK;
            }
            shop.cart.stop();
            for (int i = 0; i < 4; i++) within(5000, () -> fails(Code.UNAVAILABLE, () -> shop.order(user, id(), 12_000)));
            assertEquals(0, shop.orders());
            shop.cart.restart();
            shop.order(user, id(), 12_000);
        }
    }

    @Test
    @DisplayName("단계마다 거의 제한 시간까지 늦어도 5초 안에 답하고, 그동안 내역은 볼 수 있다")
    void slowEverywhere() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.remove = FakeCart.Mode.HANG;
            // 비우기가 멈춰도 주문은 성공한다.
            within(5000, () -> shop.order(user, id(), 12_000));
            // 다른 요청이 잠금을 쥔 채 2.5초를 쓰고, 이어서 cart도 답하지 않는다.
            try (var other = shop.connect(); var s = other.createStatement()) {
                other.setAutoCommit(false);
                var uuid = UUID.fromString(user);
                s.execute("SELECT pg_advisory_xact_lock(" + (uuid.getMostSignificantBits() ^ uuid.getLeastSignificantBits()) + ")");
                var release = Thread.startVirtualThread(() -> {
                    try {
                        Thread.sleep(2500);
                        other.rollback();
                    } catch (Exception e) {
                        throw new IllegalStateException(e);
                    }
                });
                within(5000, () -> fails(Code.UNAVAILABLE, () -> shop.order(user, id(), 12_000)));
                release.join();
                // 잠금이 끝내 풀리지 않는다.
                s.execute("SELECT pg_advisory_xact_lock(" + (uuid.getMostSignificantBits() ^ uuid.getLeastSignificantBits()) + ")");
                within(5000, () -> fails(Code.UNAVAILABLE, () -> shop.order(user, id(), 12_000)));
                other.rollback();
            }
            // 많은 사용자의 주문이 cart를 기다리는 동안에도 내역은 바로 나온다.
            shop.cart.get = FakeCart.Mode.HANG;
            int calls = shop.cart.gets.get();
            var waiting = Thread.startVirtualThread(() -> {
                try {
                    for (var r : together(20, _ -> {
                        within(5000, () -> fails(Code.UNAVAILABLE, () -> shop.order(id(), id(), 12_000)));
                        return true;
                    })) assertTrue(r.get());
                } catch (Exception e) {
                    throw new IllegalStateException(e);
                }
            });
            eventually("cart를 기다리는 주문", () -> shop.cart.gets.get() >= calls + 5);
            within(1000, () -> assertEquals(1, shop.list(user, 0, 0).getTotal()));
            waiting.join();
            assertEquals(1, shop.orders());
        }
    }

    @Test
    @DisplayName("응답이 시간 초과로 끝나도 커밋된 주문은 같은 키로 다시 찾는다")
    void findsOrderAfterTimeout() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            var key = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.remove = FakeCart.Mode.HANG; // 커밋한 뒤에 멈춘다.
            var timeout = assertThrows(StatusRuntimeException.class, () -> shop.order(user, key, 12_000, 700));
            assertEquals(Code.DEADLINE_EXCEEDED, timeout.getStatus().getCode());
            assertEquals(1, shop.orders());
            shop.cart.remove = FakeCart.Mode.OK;
            var found = shop.order(user, key, 12_000);
            assertEquals(1, shop.orders());
            assertEquals(List.of(found), shop.list(user, 0, 0).getOrdersList());
        }
    }

    @Test
    @DisplayName("저장 도중 실패하면 orders와 order_items가 모두 남지 않는다")
    void savesAllOrNothing() throws Exception {
        try (var shop = new Shop()) {
            var user = id();
            shop.cart.add(user, "mug", 1);
            shop.cart.add(user, "bag", 1);
            shop.sql("""
                    CREATE FUNCTION boom() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'secret detail'; END $$;
                    CREATE TRIGGER boom BEFORE INSERT ON order_items FOR EACH ROW WHEN (NEW.position = 2) EXECUTE FUNCTION boom()""");
            fails(Code.INTERNAL, () -> shop.order(user, id(), 51_000));
            assertEquals(0, shop.orders());
            assertEquals(0, shop.number("SELECT count(*) FROM order_items"));
            assertEquals(Map.of("mug", 1, "bag", 1), shop.cart.contents(user));
            shop.sql("DROP TRIGGER boom ON order_items");
            shop.order(user, id(), 51_000);
        }
    }
}
