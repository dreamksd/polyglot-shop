INSERT INTO products (id, name, category, price_krw, image_path, description) VALUES
    ('mug-white', '화이트 머그컵', '주방', 12000, '/static/products/mug-white.svg', '매일 쓰기 좋은 깔끔한 흰색 도자기 컵입니다. 커피와 차 모두 잘 어울립니다.'),
    ('glass-tumbler', '유리 텀블러', '주방', 18000, '/static/products/glass-tumbler.svg', '음료의 색이 그대로 보이는 투명한 내열 유리 텀블러입니다.'),
    ('wood-tray', '원목 트레이', '주방', 26000, '/static/products/wood-tray.svg', '나뭇결을 살려 다듬은 쟁반입니다. 간단한 다과를 내기에 알맞습니다.'),
    ('linen-apron', '린넨 앞치마', '주방', 32000, '/static/products/linen-apron.svg', '가볍고 빨리 마르는 린넨으로 만들었습니다. 앞면에 넉넉한 주머니가 있습니다.'),
    ('desk-lamp', '데스크 램프', '인테리어', 49000, '/static/products/desk-lamp.svg', '각도를 조절할 수 있는 책상용 조명입니다. 은은한 빛으로 눈이 편안합니다.'),
    ('ceramic-vase', '세라믹 화병', '인테리어', 28000, '/static/products/ceramic-vase.svg', '부드러운 곡선의 무광 도자기 화병입니다. 꽃 한 송이만 꽂아도 분위기가 살아납니다.'),
    ('wall-clock', '벽시계', '인테리어', 35000, '/static/products/wall-clock.svg', '숫자를 덜어 낸 간결한 디자인의 저소음 시계입니다.'),
    ('soy-candle', '소이 캔들', '인테리어', 22000, '/static/products/soy-candle.svg', '콩에서 얻은 왁스로 만든 향초입니다. 잔잔한 나무 향이 오래 이어집니다.'),
    ('canvas-bag', '캔버스 가방', '패션', 29000, '/static/products/canvas-bag.svg', '두꺼운 면으로 만든 튼튼한 가방입니다. 노트북과 책을 함께 담을 수 있습니다.'),
    ('knit-scarf', '니트 목도리', '패션', 39000, '/static/products/knit-scarf.svg', '도톰하게 짠 포근한 목도리입니다. 추운 날 목을 따뜻하게 감싸 줍니다.'),
    ('paper-notebook', '무지 노트', '문구', 6000, '/static/products/paper-notebook.svg', '줄이 없어 글과 그림을 자유롭게 담을 수 있는 노트입니다.'),
    ('brass-pen', '황동 볼펜', '문구', 24000, '/static/products/brass-pen.svg', '쓸수록 색이 깊어지는 금속 볼펜입니다. 묵직해서 안정감 있게 써집니다.')
ON CONFLICT (id) DO NOTHING;
