package shop.order;

import io.grpc.Server;
import io.grpc.netty.shaded.io.grpc.netty.NettyServerBuilder;
import io.grpc.stub.StreamObserver;
import java.io.IOException;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import shop.catalog.v1.BatchGetProductsRequest;
import shop.catalog.v1.BatchGetProductsResponse;
import shop.catalog.v1.Product;
import shop.catalog.v1.ProductCatalogServiceGrpc;

/** 상품을 바꿀 수 있는 가짜 productcatalog. 실제처럼 id 순으로 답한다. */
class FakeCatalog extends ProductCatalogServiceGrpc.ProductCatalogServiceImplBase implements AutoCloseable {
    volatile FakeCart.Mode mode = FakeCart.Mode.OK;
    final AtomicInteger calls = new AtomicInteger();
    private final Map<String, Product> products = new ConcurrentHashMap<>();
    private final Server server;

    FakeCatalog() throws IOException {
        server = listen(0);
        put("mug", "머그 \"흰색\"", 12_000);
        put("bag", "가방", 39_000);
    }

    Server listen(int port) throws IOException {
        return NettyServerBuilder.forPort(port).addService(this).build().start();
    }

    String address() {
        return "127.0.0.1:" + server.getPort();
    }

    void put(String id, String name, long price) {
        products.put(id, Product.newBuilder().setId(id).setName(name).setPriceKrw(price).build());
    }

    void remove(String id) {
        products.remove(id);
    }

    @Override
    public void batchGetProducts(BatchGetProductsRequest request, StreamObserver<BatchGetProductsResponse> observer) {
        calls.incrementAndGet();
        if (FakeCart.interrupted(mode, observer)) return;
        observer.onNext(BatchGetProductsResponse.newBuilder()
                .addAllProducts(request.getIdsList().stream().sorted().map(products::get).filter(Objects::nonNull).toList()).build());
        observer.onCompleted();
    }

    @Override
    public void close() {
        server.shutdownNow();
    }
}
