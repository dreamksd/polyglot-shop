package shop.order;

import io.grpc.StatusRuntimeException;

/** cart나 productcatalog가 정상으로 답하지 않았다. */
final class BackendUnavailable extends RuntimeException {
    private static final long serialVersionUID = 1L;

    BackendUnavailable(String service, StatusRuntimeException cause) {
        super(service + " 호출 실패", cause);
    }
}
