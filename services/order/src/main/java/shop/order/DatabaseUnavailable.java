package shop.order;

/** DB에 닿지 못했거나 제때 답하지 않았다. 커밋 중이었다면 커밋되었는지 알 수 없다. */
final class DatabaseUnavailable extends RuntimeException {
    private static final long serialVersionUID = 1L;

    DatabaseUnavailable(String message, Throwable cause) {
        super(message, cause);
    }
}
