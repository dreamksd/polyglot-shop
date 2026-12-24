CREATE TABLE products (
    id          text COLLATE "C" PRIMARY KEY,
    name        text   NOT NULL,
    description text   NOT NULL,
    price_krw   bigint NOT NULL CHECK (price_krw >= 0),
    image_path  text   NOT NULL,
    category    text   NOT NULL
);
