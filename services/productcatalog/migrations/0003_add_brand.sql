-- 직전 버전은 brand를 모르므로 기본값을 둔다.
ALTER TABLE products ADD COLUMN brand text NOT NULL DEFAULT '';
UPDATE products SET brand = v.brand
FROM (VALUES
    ('mug-white', '하루그릇'),
    ('glass-tumbler', '하루그릇'),
    ('ceramic-vase', '하루그릇'),
    ('wood-tray', '나무결'),
    ('wall-clock', '나무결'),
    ('desk-lamp', '온도담'),
    ('soy-candle', '온도담'),
    ('linen-apron', '올담'),
    ('canvas-bag', '올담'),
    ('knit-scarf', '올담'),
    ('paper-notebook', '사각사각'),
    ('brass-pen', '사각사각')
) AS v (id, brand)
WHERE products.id = v.id;
