package shop.order;

import io.grpc.Server;
import io.grpc.Status;
import io.grpc.netty.shaded.io.grpc.netty.NettyServerBuilder;
import io.grpc.stub.StreamObserver;
import java.io.IOException;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicInteger;
import shop.cart.v1.Cart;
import shop.cart.v1.CartServiceGrpc;
import shop.cart.v1.GetCartRequest;
import shop.cart.v1.Item;
import shop.cart.v1.RemoveOrderedItemsRequest;
import shop.cart.v1.RemoveOrderedItemsResponse;

/** 실제 cart처럼 수량을 빼고, 같은 주문은 한 번만 적용하는 가짜 cart */
class FakeCart extends CartServiceGrpc.CartServiceImplBase implements AutoCloseable {
    enum Mode { OK, FAIL, HANG }

    volatile Mode get = Mode.OK;
    volatile Mode remove = Mode.OK;
    /** 장바구니를 답하기 직전에 실행한다. */
    volatile Runnable beforeGet = () -> {};
    final AtomicInteger gets = new AtomicInteger();
    final AtomicInteger removes = new AtomicInteger();
    private final Map<String, LinkedHashMap<String, Integer>> carts = new ConcurrentHashMap<>();
    private final Set<String> applied = new HashSet<>();
    private final int port;
    private Server server;

    FakeCart() throws IOException {
        server = listen(0);
        port = server.getPort();
    }

    Server listen(int port) throws IOException {
        return NettyServerBuilder.forPort(port).executor(Executors.newVirtualThreadPerTaskExecutor()).addService(this).build().start();
    }

    String address() {
        return "127.0.0.1:" + port;
    }

    void stop() throws InterruptedException {
        server.shutdownNow().awaitTermination();
    }

    void restart() throws IOException {
        server = listen(port);
    }

    synchronized void add(String userId, String productId, int quantity) {
        carts.computeIfAbsent(userId, _ -> new LinkedHashMap<>()).merge(productId, quantity, Integer::sum);
    }

    synchronized Map<String, Integer> contents(String userId) {
        return Map.copyOf(carts.getOrDefault(userId, new LinkedHashMap<>()));
    }

    private synchronized Cart snapshot(String userId) {
        List<Item> items = carts.getOrDefault(userId, new LinkedHashMap<>()).entrySet().stream()
                .map(e -> Item.newBuilder().setProductId(e.getKey()).setQuantity(e.getValue()).build()).toList();
        return Cart.newBuilder().addAllItems(items).build();
    }

    private synchronized void subtract(RemoveOrderedItemsRequest request) {
        if (!applied.add(request.getOrderId())) return;
        var cart = carts.getOrDefault(request.getUserId(), new LinkedHashMap<>());
        for (var item : request.getItemsList()) {
            cart.computeIfPresent(item.getProductId(), (_, n) -> n > item.getQuantity() ? n - item.getQuantity() : null);
        }
    }

    @Override
    public void getCart(GetCartRequest request, StreamObserver<Cart> observer) {
        gets.incrementAndGet();
        beforeGet.run();
        if (interrupted(get, observer)) return;
        observer.onNext(snapshot(request.getOwner().getUserId()));
        observer.onCompleted();
    }

    @Override
    public void removeOrderedItems(RemoveOrderedItemsRequest request, StreamObserver<RemoveOrderedItemsResponse> observer) {
        removes.incrementAndGet();
        if (interrupted(remove, observer)) return;
        subtract(request);
        observer.onNext(RemoveOrderedItemsResponse.getDefaultInstance());
        observer.onCompleted();
    }

    static boolean interrupted(Mode mode, StreamObserver<?> observer) {
        if (mode == Mode.FAIL) observer.onError(Status.UNAVAILABLE.withDescription("redis 10.0.0.9 down").asRuntimeException());
        return mode != Mode.OK; // HANG이면 답하지 않는다.
    }

    @Override
    public void close() {
        server.shutdownNow();
    }
}
