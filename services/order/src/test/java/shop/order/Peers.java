package shop.order;

import io.grpc.ManagedChannel;
import io.grpc.Status;
import io.grpc.StatusRuntimeException;
import io.grpc.netty.shaded.io.grpc.netty.NettyChannelBuilder;
import io.grpc.stub.StreamObserver;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeUnit;
import shop.cart.v1.Cart;
import shop.cart.v1.GetCartRequest;
import shop.order.v1.CreateOrderRequest;
import shop.order.v1.ListOrdersRequest;
import shop.order.v1.OrderServiceGrpc;

/**
 * 런타임 이미지를 시험할 때 쓴다. 인자가 없으면 가짜 cart(50051)와 catalog(50052)를 실행하고, 주소를 주면 그
 * 주문 서비스에 동시 요청을 보낸다.
 */
final class Peers {
    private static final int ROUNDS = 20;
    private static final int CONCURRENT = 50;

    public static void main(String[] args) throws Exception {
        if (args.length == 0) serve();
        else load(args[0]);
    }

    /** 누구의 장바구니든 처음에는 상품 50종류가 담겨 있다. */
    private static void serve() throws Exception {
        var cart = new FakeCart() {
            private final Set<String> seen = ConcurrentHashMap.newKeySet();

            @Override
            public void getCart(GetCartRequest request, StreamObserver<Cart> observer) {
                var user = request.getOwner().getUserId();
                if (seen.add(user)) for (int i = 0; i < 50; i++) add(user, "p" + i, 1);
                super.getCart(request, observer);
            }
        };
        var catalog = new FakeCatalog();
        for (int i = 0; i < 50; i++) catalog.put("p" + i, "상품 " + i, 1000);
        cart.listen(50051);
        catalog.listen(50052);
        System.out.println("준비됨");
        Thread.currentThread().join();
    }

    private static void load(String address) throws Exception {
        ManagedChannel channel = NettyChannelBuilder.forTarget(address).usePlaintext().build();
        var stub = OrderServiceGrpc.newBlockingStub(channel);
        // 배포 직후의 첫 주문. JVM이 아직 느려도 단계별 제한 시간 안에 끝나야 한다.
        long begin = System.nanoTime();
        stub.withDeadlineAfter(6, TimeUnit.SECONDS).createOrder(CreateOrderRequest.newBuilder().setUserId(UUID.randomUUID().toString())
                .setIdempotencyKey(UUID.randomUUID().toString()).setExpectedTotalKrw(50_000).build());
        System.out.println("첫 주문 " + (System.nanoTime() - begin) / 1_000_000 + "ms");

        int created = 0, busy = 0;
        for (int round = 0; round < ROUNDS; round++) {
            // 사용자마다 같은 주문을 두 번씩 동시에 보내고 내역도 함께 조회한다.
            var users = new ArrayList<String>();
            for (int i = 0; i < CONCURRENT / 2; i++) users.add(UUID.randomUUID().toString());
            var key = UUID.randomUUID().toString();
            var ids = new HashSet<String>();
            for (var result : Shop.together(CONCURRENT, n -> {
                var user = users.get(n / 2);
                var client = stub.withDeadlineAfter(6, TimeUnit.SECONDS);
                try {
                    var order = client.createOrder(CreateOrderRequest.newBuilder()
                            .setUserId(user).setIdempotencyKey(key).setExpectedTotalKrw(50_000).build());
                    var list = client.listOrders(ListOrdersRequest.newBuilder().setUserId(user).build());
                    if (list.getTotal() != 1) throw new IllegalStateException("주문 수: " + list.getTotal());
                    return order.getId();
                } catch (StatusRuntimeException e) {
                    if (e.getStatus().getCode() == Status.Code.UNAVAILABLE) return null; // 몰리면 거절할 수 있다.
                    throw e;
                }
            })) {
                if (result.get() == null) busy++;
                else ids.add(result.get());
            }
            if (ids.size() > users.size()) throw new IllegalStateException("주문이 중복됨: " + ids.size());
            created += ids.size();
        }
        channel.shutdownNow();
        System.out.println("주문 " + created + "개, UNAVAILABLE " + busy + "개");
        if (created < ROUNDS * CONCURRENT / 2 * 9 / 10) throw new IllegalStateException("성공한 주문이 너무 적음");
        System.exit(0);
    }
}
