package shop.order;

import io.grpc.ConnectivityState;
import io.grpc.Deadline;
import io.grpc.ManagedChannel;
import io.grpc.StatusRuntimeException;
import io.grpc.netty.shaded.io.grpc.netty.NettyChannelBuilder;
import io.grpc.stub.AbstractStub;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;
import java.util.stream.Collectors;
import shop.cart.v1.CartServiceGrpc;
import shop.cart.v1.GetCartRequest;
import shop.cart.v1.Item;
import shop.cart.v1.Owner;
import shop.cart.v1.RemoveOrderedItemsRequest;
import shop.catalog.v1.BatchGetProductsRequest;
import shop.catalog.v1.Product;
import shop.catalog.v1.ProductCatalogServiceGrpc;

/** cart와 productcatalog 호출. 호출마다 최대 1초이고, 받은 마감 시각이 더 이르면 그때까지다. */
final class Backends implements AutoCloseable {
    private static final long CALL_TIMEOUT_MS = 1000;
    private static final long WARM_UP_TIMEOUT_MS = 3000;

    private final ManagedChannel cartChannel;
    private final ManagedChannel catalogChannel;
    private final CartServiceGrpc.CartServiceBlockingStub cart;
    private final ProductCatalogServiceGrpc.ProductCatalogServiceBlockingStub catalog;

    Backends(String cartAddr, String catalogAddr, Telemetry telemetry) {
        // 접속은 첫 호출 때 한다. 두 서비스가 없어도 시작한다.
        cartChannel = NettyChannelBuilder.forTarget("dns:///" + cartAddr).usePlaintext().build();
        catalogChannel = NettyChannelBuilder.forTarget("dns:///" + catalogAddr).usePlaintext().build();
        var interceptor = Rpc.client(telemetry);
        cart = CartServiceGrpc.newBlockingStub(cartChannel).withInterceptors(interceptor);
        catalog = ProductCatalogServiceGrpc.newBlockingStub(catalogChannel).withInterceptors(interceptor);
    }

    /**
     * 요청을 받기 전에 두 서비스에 접속하고 호출에 필요한 클래스를 불러온다. 이것을 첫 주문이 하면 1초 제한을 넘길
     * 수 있다. 답이 없거나 실패해도 시작을 막지 않는다. 사용자의 요청이 아니므로 계측하지 않는다.
     */
    void warmUp() throws InterruptedException {
        var nobody = GetCartRequest.newBuilder().setOwner(Owner.newBuilder().setUserId(new UUID(0, 0).toString())).build();
        var nothing = BatchGetProductsRequest.newBuilder().addIds("none").build();
        var calls = List.<Runnable>of(
                () -> CartServiceGrpc.newBlockingStub(cartChannel).withWaitForReady()
                        .withDeadlineAfter(WARM_UP_TIMEOUT_MS, TimeUnit.MILLISECONDS).getCart(nobody),
                () -> ProductCatalogServiceGrpc.newBlockingStub(catalogChannel).withWaitForReady()
                        .withDeadlineAfter(WARM_UP_TIMEOUT_MS, TimeUnit.MILLISECONDS).batchGetProducts(nothing));
        var threads = calls.stream().map(call -> Thread.startVirtualThread(() -> {
            try {
                call.run();
            } catch (StatusRuntimeException e) {
                // 실제 요청이 다시 접속한다.
            }
        })).toList();
        for (var thread : threads) thread.join();
    }

    List<Item> cartItems(UUID userId, Deadline deadline) {
        var request = GetCartRequest.newBuilder().setOwner(Owner.newBuilder().setUserId(userId.toString())).build();
        return call("cart", () -> ready(cart, cartChannel, deadline).getCart(request)).getItemsList();
    }

    /** 다시 불러도 cart가 같은 orderId를 한 번만 적용한다. */
    void removeOrderedItems(UUID userId, UUID orderId, List<Item> items, Deadline deadline) {
        var request = RemoveOrderedItemsRequest.newBuilder()
                .setUserId(userId.toString()).setOrderId(orderId.toString()).addAllItems(items).build();
        call("cart", () -> ready(cart, cartChannel, deadline).removeOrderedItems(request));
    }

    /** 없는 상품은 결과에서 빠진다. */
    Map<String, Product> products(List<String> ids, Deadline deadline) {
        var request = BatchGetProductsRequest.newBuilder().addAllIds(ids).build();
        return call("productcatalog", () -> ready(catalog, catalogChannel, deadline).batchGetProducts(request))
                .getProductsList().stream().collect(Collectors.toMap(Product::getId, p -> p, (first, _) -> first));
    }

    private static <S extends AbstractStub<S>> S ready(S stub, ManagedChannel channel, Deadline deadline) {
        // 접속에 실패하면 다음 접속까지의 간격이 2분까지 늘어난다. 호출할 때마다 바로 다시 접속해, 상대가 돌아오면 곧 회복한다.
        if (channel.getState(false) == ConnectivityState.TRANSIENT_FAILURE) channel.resetConnectBackoff();
        return stub.withDeadline(Deadline.after(CALL_TIMEOUT_MS, TimeUnit.MILLISECONDS).minimum(deadline)).withWaitForReady();
    }

    private static <T> T call(String service, Supplier<T> request) {
        try {
            return request.get();
        } catch (StatusRuntimeException e) {
            throw new BackendUnavailable(service, e);
        }
    }

    @Override
    public void close() {
        cartChannel.shutdownNow();
        catalogChannel.shutdownNow();
    }
}
