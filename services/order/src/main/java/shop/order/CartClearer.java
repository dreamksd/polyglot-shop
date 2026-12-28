package shop.order;

import io.grpc.Deadline;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.TimeUnit;
import shop.cart.v1.Item;

/**
 * 주문한 상품을 장바구니에서 뺀다. 실패하면 orders.cart_cleared_at이 NULL로 남고, 프로세스가 다시 시작되어도 주기적인
 * 재시도가 이어진다. cart는 같은 주문을 48시간 동안 한 번만 적용하므로 겹쳐서 불러도 된다.
 */
final class CartClearer {
    private static final int BATCH = 100;
    private static final long MARK_TIMEOUT_MS = 1500;
    private static final long SWEEP_QUERY_TIMEOUT_MS = 5000;
    // 다른 트랜잭션이 이미 표시하고 있으면 기다리지 않는다. 그쪽이 되돌려지면 다음 재시도에서 표시한다.
    private static final String MARK = """
            UPDATE orders SET cart_cleared_at = clock_timestamp()
            WHERE id = (SELECT id FROM orders WHERE id = ? AND cart_cleared_at IS NULL FOR UPDATE SKIP LOCKED)""";

    private final Database db;
    private final Backends backends;
    private final Telemetry telemetry;
    private final Log log;
    // 이 시각까지의 주문은 포기했다고 이미 알렸다. 재시작하면 한 번 더 알린다.
    private OffsetDateTime abandonedUntil = OffsetDateTime.of(1970, 1, 1, 0, 0, 0, 0, ZoneOffset.UTC);

    record Pending(UUID orderId, UUID userId, List<Item> items) {}

    CartClearer(Database db, Backends backends, Telemetry telemetry, Log log) {
        this.db = db;
        this.backends = backends;
        this.telemetry = telemetry;
        this.log = log;
    }

    /** 커밋한 주문의 장바구니를 비운다. 주문은 이미 성공했으므로 실패해도 예외를 던지지 않는다. */
    void clearAfterOrder(Pending order, Deadline deadline) {
        try {
            backends.removeOrderedItems(order.userId(), order.orderId(), order.items(), deadline);
            // 표시하다가 응답이 늦어질 것 같으면 재시도에 맡긴다.
            if (deadline.timeRemaining(TimeUnit.MILLISECONDS) > MARK_TIMEOUT_MS) mark(order.orderId(), MARK_TIMEOUT_MS);
        } catch (BackendUnavailable | DatabaseUnavailable e) {
            warn(order, e);
        }
    }

    /** 이 사용자의 아직 비우지 못한 주문을 비운다. 비운 것이 있으면 true. 표시는 tx를 커밋해야 남는다. */
    boolean clearPending(Database.Transaction tx, UUID userId, Deadline deadline) {
        var orders = tx.query("SELECT orders", """
                SELECT o.id, o.user_id, i.product_id, i.quantity
                FROM orders o JOIN order_items i ON i.order_id = o.id
                WHERE o.user_id = ? AND o.cart_cleared_at IS NULL
                ORDER BY o.created_at, o.id, i.position""", CartClearer::readPending, userId);
        for (var order : orders) {
            backends.removeOrderedItems(userId, order.orderId(), order.items(), deadline);
            tx.update("UPDATE orders", "UPDATE orders SET cart_cleared_at = clock_timestamp() WHERE id = ?", order.orderId());
        }
        return !orders.isEmpty();
    }

    /** 24시간이 지나지 않은 주문을 다시 비운다. */
    void sweep() {
        reportAbandoned();
        // 계속 실패하는 주문이 다른 주문을 막지 않도록 순서를 섞는다.
        var orders = db.queryQuietly(deadline(SWEEP_QUERY_TIMEOUT_MS), """
                SELECT o.id, o.user_id, i.product_id, i.quantity
                FROM (SELECT id, user_id FROM orders
                      WHERE cart_cleared_at IS NULL AND created_at > now() - interval '24 hours'
                      ORDER BY random() LIMIT ?) o
                JOIN order_items i ON i.order_id = o.id
                ORDER BY o.id, i.position""", CartClearer::readPending, BATCH);
        if (orders.isEmpty()) return;
        var span = telemetry.tracer.spanBuilder("retry cart clearing").setNoParent().startSpan();
        try (var _ = span.makeCurrent()) {
            for (var order : orders) {
                try {
                    backends.removeOrderedItems(order.userId(), order.orderId(), order.items(), deadline(SWEEP_QUERY_TIMEOUT_MS));
                } catch (BackendUnavailable e) {
                    warn(order, e);
                    return; // cart가 멈췄을 가능성이 크다. 남은 주문은 다음에 한다.
                }
                mark(order.orderId(), SWEEP_QUERY_TIMEOUT_MS);
                log.info("주문한 상품을 장바구니에서 뺌", "order_id", order.orderId());
            }
        } finally {
            span.end();
        }
    }

    private void reportAbandoned() {
        record Abandoned(UUID id, OffsetDateTime createdAt) {}
        var orders = db.<List<Abandoned>>queryQuietly(deadline(SWEEP_QUERY_TIMEOUT_MS), """
                SELECT id, created_at FROM orders
                WHERE cart_cleared_at IS NULL AND created_at > ? AND created_at <= now() - interval '24 hours'
                ORDER BY created_at LIMIT ?""", rows -> {
                    var found = new ArrayList<Abandoned>();
                    while (rows.next()) found.add(new Abandoned(rows.getObject(1, UUID.class), rows.getObject(2, OffsetDateTime.class)));
                    return found;
                }, abandonedUntil, BATCH);
        for (var order : orders) {
            log.error("24시간 동안 장바구니를 비우지 못해 재시도를 포기함", "order_id", order.id());
            abandonedUntil = order.createdAt();
        }
    }

    private void mark(UUID orderId, long timeoutMs) {
        db.update(deadline(timeoutMs), "UPDATE orders", MARK, orderId);
    }

    private void warn(Pending order, RuntimeException e) {
        log.warn("장바구니를 비우지 못함. 나중에 다시 시도함", "order_id", order.orderId(), "error", Log.describe(e));
    }

    private static Deadline deadline(long ms) {
        return Deadline.after(ms, TimeUnit.MILLISECONDS);
    }

    private static List<Pending> readPending(ResultSet rows) throws SQLException {
        var orders = new LinkedHashMap<UUID, Pending>();
        while (rows.next()) {
            var userId = rows.getObject(2, UUID.class);
            orders.computeIfAbsent(rows.getObject(1, UUID.class), id -> new Pending(id, userId, new ArrayList<>()))
                    .items().add(Item.newBuilder().setProductId(rows.getString(3)).setQuantity(rows.getInt(4)).build());
        }
        return List.copyOf(orders.values());
    }
}
