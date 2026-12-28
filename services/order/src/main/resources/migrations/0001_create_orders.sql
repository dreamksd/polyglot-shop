CREATE TABLE orders (
    id              uuid PRIMARY KEY,
    user_id         uuid        NOT NULL,
    idempotency_key uuid        NOT NULL,
    status          text        NOT NULL,  -- PLACED: 주문 접수
    total_krw       bigint      NOT NULL CHECK (total_krw >= 0),
    created_at      timestamptz NOT NULL,
    cart_cleared_at timestamptz,           -- 주문한 상품을 장바구니에서 뺀 시각. 아직이면 NULL
    UNIQUE (user_id, idempotency_key)
);

CREATE INDEX orders_user_latest ON orders (user_id, created_at DESC, id DESC);
CREATE INDEX orders_cart_not_cleared ON orders (created_at) WHERE cart_cleared_at IS NULL;

CREATE TABLE order_items (
    order_id       uuid    NOT NULL REFERENCES orders (id),
    position       integer NOT NULL,
    product_id     text    NOT NULL,
    name           text    NOT NULL,  -- 주문 당시 상품명
    unit_price_krw bigint  NOT NULL CHECK (unit_price_krw >= 0),  -- 주문 당시 단가
    quantity       integer NOT NULL CHECK (quantity > 0),
    PRIMARY KEY (order_id, position)
);
