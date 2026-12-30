package shop.order;

import com.google.protobuf.MessageLite;
import io.grpc.Context;
import io.grpc.Deadline;
import io.grpc.Status;
import io.grpc.StatusRuntimeException;
import io.grpc.stub.StreamObserver;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.metrics.LongCounter;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.OffsetDateTime;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;
import java.util.regex.Pattern;
import shop.cart.v1.Item;
import shop.order.v1.CreateOrderRequest;
import shop.order.v1.GetOrderRequest;
import shop.order.v1.ListBestSellersRequest;
import shop.order.v1.ListBestSellersResponse;
import shop.order.v1.ListOrdersRequest;
import shop.order.v1.ListOrdersResponse;
import shop.order.v1.Order;
import shop.order.v1.OrderItem;
import shop.order.v1.OrderServiceGrpc;
import shop.order.v1.OrderStatus;

/** 주문. 오류 문구에는 요청 내용을 넣지 않는다. */
final class Orders extends OrderServiceGrpc.OrderServiceImplBase {
    // 단계별 제한 시간을 모두 더하면 5초를 넘으므로, 전체 마감 시각을 정하고 각 단계는 남은 시간까지만 쓴다.
    private static final long CREATE_TIMEOUT_MS = 4500;
    private static final long SLOT_TIMEOUT_MS = 2500;
    private static final long LOCK_TIMEOUT_MS = 3000;
    private static final long READ_TIMEOUT_MS = 1500;
    // 주문은 cart와 catalog의 답을 기다리는 동안 DB 연결을 쥐고 있다. 두 서비스가 느려도 내역 조회와 재시도가
    // 쓸 연결을 남긴다.
    private static final int MAX_CREATING = 5;

    private static final int DEFAULT_LIMIT = 20;
    private static final int MAX_LIMIT = 100;
    private static final Pattern UUID_FORMAT = Pattern.compile("[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}");
    private static final String PLACED = "PLACED";
    private static final AttributeKey<String> RESULT = AttributeKey.stringKey("result");

    private final Database db;
    private final Backends backends;
    private final CartClearer clearer;
    private final Log log;
    private final Semaphore creating = new Semaphore(MAX_CREATING, true);
    private final LongCounter orders;

    Orders(Database db, Backends backends, CartClearer clearer, Telemetry telemetry, Log log) {
        this.db = db;
        this.backends = backends;
        this.clearer = clearer;
        this.log = log;
        this.orders = telemetry.meter.counterBuilder("shop.orders").setDescription("주문 시도의 결과").build();
        // 첫 번째 증가도 그래프에 보이도록 0부터 보낸다.
        for (var result : List.of("created", "replayed", "rejected", "failed")) count(result, 0);
    }

    @Override
    public void createOrder(CreateOrderRequest request, StreamObserver<Order> observer) {
        reply(observer, () -> {
            try {
                return create(request);
            } catch (StatusRuntimeException e) {
                count("rejected", 1);
                throw e;
            } catch (RuntimeException e) {
                count("failed", 1);
                throw e;
            }
        });
    }

    @Override
    public void getOrder(GetOrderRequest request, StreamObserver<Order> observer) {
        reply(observer, () -> {
            var userId = uuid(request.getUserId(), "사용자 ID");
            var orderId = uuid(request.getOrderId(), "주문 ID");
            var found = db.query(until(READ_TIMEOUT_MS), "SELECT orders", FIND + " WHERE o.id = ? AND o.user_id = ? ORDER BY i.position",
                    Orders::readOrders, orderId, userId);
            if (found.isEmpty()) throw error(Status.NOT_FOUND, "주문을 찾을 수 없습니다");
            return found.getFirst();
        });
    }

    @Override
    public void listOrders(ListOrdersRequest request, StreamObserver<ListOrdersResponse> observer) {
        reply(observer, () -> {
            var userId = uuid(request.getUserId(), "사용자 ID");
            int limit = limit(request.getLimit());
            if (request.getOffset() < 0) throw error(Status.INVALID_ARGUMENT, "시작 위치가 올바르지 않습니다");
            // 전체 수와 목록이 어긋나지 않게 한 문장으로 읽는다. 목록이 비어도 전체 수가 담긴 한 줄은 나온다.
            return db.query(until(READ_TIMEOUT_MS), "SELECT orders", """
                    WITH page AS (
                        SELECT id, status, total_krw, created_at FROM orders
                        WHERE user_id = ? ORDER BY created_at DESC, id DESC LIMIT ? OFFSET ?
                    )
                    SELECT o.id, o.status, o.total_krw, o.created_at, i.product_id, i.name, i.unit_price_krw, i.quantity, t.total
                    FROM (SELECT count(*) AS total FROM orders WHERE user_id = ?) t
                    LEFT JOIN page o ON true
                    LEFT JOIN order_items i ON i.order_id = o.id
                    ORDER BY o.created_at DESC, o.id DESC, i.position""", Orders::readPage, userId, limit, request.getOffset(), userId);
        });
    }

    @Override
    public void listBestSellers(ListBestSellersRequest request, StreamObserver<ListBestSellersResponse> observer) {
        reply(observer, () -> db.query(until(READ_TIMEOUT_MS), "SELECT order_items", """
                SELECT i.product_id FROM orders o JOIN order_items i ON i.order_id = o.id
                WHERE o.created_at >= now() - interval '30 days'
                GROUP BY i.product_id ORDER BY sum(i.quantity) DESC, i.product_id COLLATE "C" LIMIT ?""", rows -> {
                    var found = ListBestSellersResponse.newBuilder();
                    while (rows.next()) found.addProductIds(rows.getString(1));
                    return found.build();
                }, limit(request.getLimit())));
    }

    private record Quote(List<OrderItem> items, long total) {}

    private record Placed(Order order, boolean created) {}

    private Order create(CreateOrderRequest request) {
        var userId = uuid(request.getUserId(), "사용자 ID");
        var key = uuid(request.getIdempotencyKey(), "중복 방지 키");
        if (request.getExpectedTotalKrw() < 0) throw error(Status.INVALID_ARGUMENT, "합계가 올바르지 않습니다");

        var deadline = Deadline.after(CREATE_TIMEOUT_MS, TimeUnit.MILLISECONDS);
        var placed = place(userId, key, request.getExpectedTotalKrw(), callerLimit(deadline));
        var order = placed.order();
        count(placed.created() ? "created" : "replayed", 1);
        if (!placed.created()) return order;

        log.info("주문 생성", "order_id", order.getId(), "user_id", userId, "total_krw", order.getTotalKrw());
        var items = order.getItemsList().stream()
                .map(i -> Item.newBuilder().setProductId(i.getProductId()).setQuantity(i.getQuantity()).build()).toList();
        // 호출자가 이미 떠났어도 비운다.
        Context.ROOT.run(() -> clearer.clearAfterOrder(new CartClearer.Pending(UUID.fromString(order.getId()), userId, items), deadline));
        return order;
    }

    private Placed place(UUID userId, UUID key, long expectedTotal, Deadline deadline) {
        acquireSlot(deadline);
        try (var tx = db.begin(deadline)) {
            // 같은 사용자의 주문은 하나씩 처리한다. 잠금은 트랜잭션이 끝나면 풀린다.
            long wait = Math.clamp(deadline.timeRemaining(TimeUnit.MILLISECONDS), 1, LOCK_TIMEOUT_MS);
            tx.query("SELECT set_config", "SELECT set_config('lock_timeout', ?, true)", _ -> null, String.valueOf(wait));
            tx.query("SELECT pg_advisory_xact_lock", "SELECT pg_advisory_xact_lock(?)", _ -> null,
                    userId.getMostSignificantBits() ^ userId.getLeastSignificantBits());

            var existing = tx.query("SELECT orders", FIND + " WHERE o.user_id = ? AND o.idempotency_key = ? ORDER BY i.position",
                    Orders::readOrders, userId, key);
            if (!existing.isEmpty()) return new Placed(existing.getFirst(), false);

            boolean cleared = clearer.clearPending(tx, userId, deadline);
            Quote quote;
            try {
                quote = quote(userId, expectedTotal, deadline);
            } catch (RuntimeException e) {
                // 주문하지 않더라도 비웠다는 표시는 남긴다. 여기까지 바꾼 것은 그 표시뿐이다.
                if (cleared) commitAfter(tx, e);
                throw e;
            }
            var order = insert(tx, userId, key, quote);
            tx.commit();
            return new Placed(order, true);
        } finally {
            creating.release();
        }
    }

    private void acquireSlot(Deadline deadline) {
        try {
            long wait = Math.min(SLOT_TIMEOUT_MS, deadline.timeRemaining(TimeUnit.MILLISECONDS));
            if (creating.tryAcquire(wait, TimeUnit.MILLISECONDS)) return;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        throw new DatabaseUnavailable("처리 중인 주문이 많음", null);
    }

    private static void commitAfter(Database.Transaction tx, RuntimeException cause) {
        try {
            tx.commit();
        } catch (RuntimeException e) {
            cause.addSuppressed(e);
        }
    }

    /** 장바구니에 현재 이름과 가격을 붙이고, 사용자가 확인한 합계와 같은지 본다. */
    private Quote quote(UUID userId, long expectedTotal, Deadline deadline) {
        var cart = backends.cartItems(userId, deadline);
        if (cart.isEmpty()) throw error(Status.FAILED_PRECONDITION, "장바구니가 비어 있습니다");
        var products = backends.products(cart.stream().map(Item::getProductId).toList(), deadline);
        var items = new ArrayList<OrderItem>();
        long total = 0;
        for (var item : cart) {
            var product = products.get(item.getProductId());
            if (product == null) throw error(Status.FAILED_PRECONDITION, "판매하지 않는 상품이 있습니다");
            items.add(OrderItem.newBuilder().setProductId(product.getId()).setName(product.getName())
                    .setUnitPriceKrw(product.getPriceKrw()).setQuantity(item.getQuantity()).build());
            total = Math.addExact(total, Math.multiplyExact(product.getPriceKrw(), (long) item.getQuantity()));
        }
        if (total != expectedTotal) throw error(Status.ABORTED, "가격이나 장바구니가 바뀌었습니다");
        return new Quote(items, total);
    }

    private static Order insert(Database.Transaction tx, UUID userId, UUID key, Quote quote) {
        var id = UUID.randomUUID();
        var items = quote.items();
        // 잠금을 기다린 시간이 순서를 바꾸지 않도록 now() 대신 저장하는 시각을 쓴다.
        var createdAt = tx.query("INSERT orders, order_items", """
                WITH created AS (
                    INSERT INTO orders (id, user_id, idempotency_key, status, total_krw, created_at)
                    VALUES (?, ?, ?, ?, ?, clock_timestamp()) RETURNING id, created_at
                ), items AS (
                    INSERT INTO order_items (order_id, position, product_id, name, unit_price_krw, quantity)
                    SELECT c.id, i.position, i.product_id, i.name, i.price, i.quantity
                    FROM created c, unnest(?, ?, ?, ?) WITH ORDINALITY AS i (product_id, name, price, quantity, position)
                )
                SELECT created_at FROM created""", rows -> {
                    rows.next();
                    return rows.getObject(1, OffsetDateTime.class);
                }, id, userId, key, PLACED, quote.total(),
                items.stream().map(OrderItem::getProductId).toArray(String[]::new),
                items.stream().map(OrderItem::getName).toArray(String[]::new),
                items.stream().map(OrderItem::getUnitPriceKrw).toArray(Long[]::new),
                items.stream().map(OrderItem::getQuantity).toArray(Integer[]::new));
        return Order.newBuilder().setId(id.toString()).setStatus(OrderStatus.ORDER_STATUS_PLACED).addAllItems(items)
                .setTotalKrw(quote.total()).setCreatedAtUnix(createdAt.toEpochSecond()).build();
    }

    private static final String FIND = """
            SELECT o.id, o.status, o.total_krw, o.created_at, i.product_id, i.name, i.unit_price_krw, i.quantity
            FROM orders o JOIN order_items i ON i.order_id = o.id""";

    /** 같은 주문의 상품은 이어서 나온다. */
    private static List<Order> readOrders(ResultSet rows) throws SQLException {
        var found = new ArrayList<Order>();
        while (rows.next()) addRow(found, rows);
        return found;
    }

    private static ListOrdersResponse readPage(ResultSet rows) throws SQLException {
        var found = new ArrayList<Order>();
        int total = 0;
        while (rows.next()) {
            total = rows.getInt(9);
            if (rows.getString(1) != null) addRow(found, rows);
        }
        return ListOrdersResponse.newBuilder().addAllOrders(found).setTotal(total).build();
    }

    private static void addRow(List<Order> orders, ResultSet rows) throws SQLException {
        var id = rows.getString(1);
        var item = OrderItem.newBuilder().setProductId(rows.getString(5)).setName(rows.getString(6))
                .setUnitPriceKrw(rows.getLong(7)).setQuantity(rows.getInt(8));
        if (!orders.isEmpty() && orders.getLast().getId().equals(id)) {
            orders.set(orders.size() - 1, orders.getLast().toBuilder().addItems(item).build());
            return;
        }
        orders.add(Order.newBuilder().setId(id)
                .setStatus(PLACED.equals(rows.getString(2)) ? OrderStatus.ORDER_STATUS_PLACED : OrderStatus.ORDER_STATUS_UNSPECIFIED)
                .setTotalKrw(rows.getLong(3))
                .setCreatedAtUnix(rows.getObject(4, OffsetDateTime.class).toEpochSecond())
                .addItems(item).build());
    }

    private void count(String result, long n) {
        orders.add(n, Attributes.of(RESULT, result));
    }

    private static Deadline until(long ms) {
        return callerLimit(Deadline.after(ms, TimeUnit.MILLISECONDS));
    }

    /** 호출자가 더 일찍 떠난다면 그때까지만 처리한다. */
    private static Deadline callerLimit(Deadline deadline) {
        var caller = Context.current().getDeadline();
        return caller == null ? deadline : deadline.minimum(caller);
    }

    private static int limit(int requested) {
        if (requested < 0 || requested > MAX_LIMIT) throw error(Status.INVALID_ARGUMENT, "한 번에 볼 수 있는 개수를 벗어났습니다");
        return requested == 0 ? DEFAULT_LIMIT : requested;
    }

    private static UUID uuid(String value, String what) {
        if (!UUID_FORMAT.matcher(value).matches()) throw error(Status.INVALID_ARGUMENT, what + "가 올바르지 않습니다");
        return UUID.fromString(value);
    }

    private static StatusRuntimeException error(Status status, String message) {
        return status.withDescription(message).asRuntimeException();
    }

    /** 결과나 오류를 보낸다. 예상하지 못한 오류는 원인을 로그에만 적는다. */
    private <T extends MessageLite> void reply(StreamObserver<T> observer, Supplier<T> handler) {
        T response;
        try {
            response = handler.get();
        } catch (StatusRuntimeException e) {
            observer.onError(e);
            return;
        } catch (DatabaseUnavailable | BackendUnavailable e) {
            log.error("필요한 서비스를 사용할 수 없음", "error", Log.describe(e));
            observer.onError(error(Status.UNAVAILABLE, "주문 정보를 잠시 사용할 수 없습니다"));
            return;
        } catch (RuntimeException e) {
            log.error("요청 처리 실패", "error", Log.describe(e), "at", e.getStackTrace()[0]);
            observer.onError(error(Status.INTERNAL, "요청을 처리하지 못했습니다"));
            return;
        }
        observer.onNext(response);
        observer.onCompleted();
    }
}
