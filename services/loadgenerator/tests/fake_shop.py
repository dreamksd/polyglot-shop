"""가짜 쇼핑몰. 화면의 모양, 쿠키, 이동, 출처 검사는 services/frontend의 템플릿과 핸들러를 따른다.

실제 브라우저가 보내지 않을 요청은 violations에 남긴다. 실행하면 8080에서 듣고 GET /state로 상태를 알려준다.
"""

import json
import re
import secrets
import sys
import threading
import time
import uuid
from collections import Counter
from html import escape
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlencode, urlsplit

PAGE_SIZE = 12
# 이스케이프와 퍼센트 인코딩이 필요한 이름과 ID도 넣는다.
PRODUCTS = {
    "tea&cup": ("찻잔 <b>세트</b> & 받침", 12000),
    "한글-id": ("나무 쟁반", 30000),
    **{f"item-{n}": (f"상품{n} 흰색 머그", 1000 * n) for n in range(1, 29)},
}
UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")
EMAIL = re.compile(r"load-[a-z0-9]{1,16}-\d+@test\.invalid")


class FakeShop:
    def __init__(self, port: int = 0):
        self.lock = threading.RLock()
        self.passwords: dict[str, str] = {}
        self.sessions: dict[str, str] = {}
        self.carts: dict[str, dict[str, int]] = {}
        self.orders: dict[str, list[dict]] = {}
        self.keys: dict[str, str] = {}
        self.secrets: set[str] = set()  # 로그에 나오면 안 되는 값
        self.requests: Counter = Counter()
        self.statuses: Counter = Counter()
        self.violations: list[str] = []
        # 요청마다 부른다. 상태 코드를 돌려주면 그 오류로, "drop"이면 처리한 뒤 답하지 않고 끊는다.
        self.fault = lambda method, path, count: None
        self.hanging = threading.Event()
        self.price_changes = 0  # 이만큼의 주문에 가격이 바뀌었다고 답한다.
        self.full = False
        shop = self

        class Handler(_Handler):
            pass

        Handler.shop = shop
        self.server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_port}"

    def start(self) -> "FakeShop":
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()

    def state(self) -> dict:
        with self.lock:
            return {
                "requests": sum(self.requests.values()),
                "accounts": len(self.passwords),
                "orders": sum(map(len, self.orders.values())),
                "carts": sum(1 for cart in self.carts.values() if cart),
                "filled": len(self.carts),
                "hanging": self.hanging.is_set(),
                "violations": self.violations[:10],
                "routes": {" ".join(k): v for k, v in self.requests.items()},
            }


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    shop: FakeShop

    def log_message(self, *_) -> None:
        pass

    def do_GET(self) -> None:
        self._handle()

    def do_POST(self) -> None:
        self._handle()

    def _handle(self) -> None:
        shop = self.shop
        self.cookies_out: list[str] = []
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        self.form = {k: v[-1] for k, v in parse_qs(body, keep_blank_values=True).items()}
        url = urlsplit(self.path)
        self.query = {k: v[-1] for k, v in parse_qs(url.query).items()}
        if url.path == "/state":
            return self._reply(200, json.dumps(shop.state()), kind="application/json")
        while shop.hanging.is_set():
            time.sleep(0.05)
        path = re.sub(r"^(/products|/cart/items|/orders)/.+", r"\1/{id}", url.path)
        with shop.lock:
            shop.requests[self.command, path] += 1
            fault = shop.fault(self.command, path, shop.requests[self.command, path])
            if isinstance(fault, int):
                return self._message(fault)
            self.dropped = fault == "drop"
            jar = SimpleCookie(self.headers.get("Cookie") or "")
            self.token = jar["session"].value if "session" in jar else ""
            self.guest = jar["cart"].value if "cart" in jar else ""
            self.email = shop.sessions.get(self.token, "")
            if self.command == "POST" and not self._same_origin():
                return self._message(403)
            self._route(url.path)

    def _same_origin(self) -> bool:
        same = self.headers.get("Origin") == f"http://{self.headers.get('Host')}"
        same = same and self.headers.get("Sec-Fetch-Site") == "same-origin"
        if not same:
            self._violation("다른 출처의 POST")
        return same

    def _violation(self, what: str) -> None:
        self.shop.violations.append(what)

    def _route(self, path: str) -> None:
        first, _, rest = path.removeprefix("/").partition("/")
        rest = unquote(rest)
        match self.command, first, bool(rest):
            case "GET", "products", False:
                self._list()
            case "GET", "products", True:
                self._detail(rest)
            case "GET", "signup" | "login", False:
                self._auth_form(200)
            case "POST", "signup" | "login", False:
                self._authenticate(path)
            case "POST", "logout", False:
                self.shop.sessions.pop(self.token, None)
                self._cookie("session", "")
                self._redirect("/products")
            case "GET", "cart", False:
                self._cart_page()
            case "POST", "cart", True if rest == "items":
                self._add()
            case "POST", "cart", True if rest.startswith("items/"):
                self._set(rest.removeprefix("items/"))
            case "GET", "checkout", False:
                self._checkout(200)
            case "POST", "orders", False:
                self._order()
            case "GET", "orders", _:
                self._orders(rest)
            case _:
                self._violation(f"없는 화면: {self.command} {path}")
                self._message(404)

    # --- 상품
    def _shelves(self, ids) -> str:
        items = "".join(
            f'<li data-product-id="{escape(i)}">\n<a href="/products/{quote(i, safe="&")}">\n<span class="stand"><img src="/i.svg" alt=""></span>\n'
            f'<span class="tag"><span class="name">{escape(PRODUCTS[i][0])}</span><span class="price">{PRODUCTS[i][1]:,}원</span></span>\n</a>\n</li>\n'
            for i in ids
        ).replace("/tea&cup", "/tea&amp;cup")
        return f'<ul class="shelves">\n{items}</ul>'

    def _list(self) -> None:
        q, page = self.query.get("q", ""), int(self.query.get("page", 1))
        found = [i for i, (name, _) in PRODUCTS.items() if q in name]
        pages = max(1, -(-len(found) // PAGE_SIZE))
        if not found:
            return self._page(200, '<div class="message"><p><a class="button" href="/products">전체 상품 보기</a></p></div>')
        link = lambda n: escape("/products?" + urlencode({"page": n} | ({"q": q} if q else {})))
        nav = f'<a href="{link(page - 1)}" rel="prev">이전</a>' if page > 1 else "<span></span>"
        nav += f"<span>{page} / {pages}</span>"
        nav += f'<a href="{link(page + 1)}" rel="next">다음</a>' if page < pages else "<span></span>"
        shown = found[(page - 1) * PAGE_SIZE : page * PAGE_SIZE]
        self._page(200, f'{self._shelves(shown)}\n<nav class="pages">{nav}</nav>', q)

    def _detail(self, product: str) -> None:
        if product not in PRODUCTS:
            self._violation("없는 상품")
            return self._message(404)
        recommended = [i for i in PRODUCTS if i != product][:4]
        self._page(200, f"""<h1>{escape(PRODUCTS[product][0])}</h1>
<form class="add" method="post" action="/cart/items">
<input type="hidden" name="product_id" value="{escape(product)}">
<input type="number" id="quantity" name="quantity" value="1" min="1" max="99" required>
<button class="button">장바구니에 담기</button>
</form><section class="recommended"><h2>함께 보면 좋은 상품</h2>{self._shelves(recommended)}</section>""")

    # --- 회원
    def _auth_form(self, code: int) -> None:
        action = urlsplit(self.path).path
        target = self.form.get("next") or self.query.get("next", "/products")
        self._page(code, f"""<form method="post" action="{action}">
<input type="hidden" name="next" value="{escape(target)}">
<input type="email" id="email" name="email" value="" required>
<input type="password" id="password" name="password" required>
<button class="button">확인</button></form>""")

    def _authenticate(self, path: str) -> None:
        shop, email, password = self.shop, self.form.get("email", ""), self.form.get("password", "")
        if not EMAIL.fullmatch(email) or len(password) < 16 or "next" not in self.form:
            self._violation("잘못된 가입·로그인 폼")
        shop.secrets |= {email, password}
        if path == "/signup":
            if email in shop.passwords:
                return self._auth_form(409)
            shop.passwords[email] = password
        elif shop.passwords.get(email) != password:
            self._violation("틀린 로그인")
            return self._auth_form(401)
        token = secrets.token_urlsafe(32)
        shop.secrets.add(token)
        shop.sessions[token] = email
        self._cookie("session", token)
        for product, n in shop.carts.pop(self.guest, {}).items():
            cart = shop.carts.setdefault(email, {})
            cart[product] = min(99, cart.get(product, 0) + n)
        if self.guest:
            self._cookie("cart", "")
        self._redirect(self.form["next"])

    # --- 장바구니
    def _cart(self) -> dict[str, int]:
        return self.shop.carts.get(self.email or self.guest, {})

    def _quantity(self, least: int) -> int | None:
        raw = self.form.get("quantity", "")
        if raw.isdigit() and least <= int(raw) <= 99:
            return int(raw)
        self._violation("잘못된 수량")
        self._message(400)
        return None

    def _add(self) -> None:
        product, n = self.form.get("product_id", ""), self._quantity(1)
        if n is None:
            return
        if product not in PRODUCTS:
            self._violation("없는 상품을 담음")
            return self._message(404)
        if self.shop.full:
            return self._message(409)
        if not self.email and not self.guest:
            self.guest = secrets.token_urlsafe(32)
            self.shop.secrets.add(self.guest)
            self._cookie("cart", self.guest)
        cart = self.shop.carts.setdefault(self.email or self.guest, {})
        cart[product] = cart.get(product, 0) + n
        self._redirect("/cart")

    def _set(self, product: str) -> None:
        n, cart = self._quantity(0), self._cart()
        if n is None:
            return
        if n == 0:
            cart.pop(product, None)
        elif product not in cart:
            return self._message(404)
        else:
            cart[product] = n
        self._redirect("/cart")

    def _cart_page(self) -> None:
        cart = self._cart()
        if not cart:
            return self._page(200, '<p class="lead">장바구니가 비어 있습니다.</p>')
        lines = ""
        for product, n in cart.items():
            action = escape("/cart/items/" + quote(product, safe="&"))
            lines += f"""<li data-product-id="{escape(product)}">
<p class="name"><a href="/products/{escape(quote(product, safe="&"))}">{escape(PRODUCTS[product][0])}</a></p>
<form method="post" action="{action}"><input type="number" name="quantity" value="{n}" min="1" max="99"><button>변경</button></form>
<form method="post" action="{action}"><input type="hidden" name="quantity" value="0"><button class="plain">빼기</button></form></li>"""
        self._page(200, f'<ul class="lines">{lines}</ul><a class="button" href="/checkout">주문하기</a>')

    # --- 주문
    def _total(self) -> int:
        return sum(PRODUCTS[i][1] * n for i, n in self._cart().items())

    def _checkout(self, code: int) -> None:
        if not self.email:
            return self._redirect("/login?next=%2Fcheckout")
        if not self._cart():
            return self._redirect("/cart")
        self._page(code, f"""<form method="post" action="/orders">
<input type="hidden" name="idempotency_key" value="{uuid.uuid4()}">
<input type="hidden" name="expected_total" value="{self._total()}">
<button class="button">주문하기</button></form>""")

    def _order(self) -> None:
        shop, key = self.shop, self.form.get("idempotency_key", "")
        if not self.email:
            return self._redirect("/login?next=%2Fcheckout")
        if not UUID.fullmatch(key):
            self._violation("잘못된 주문 키")
            return self._message(400)
        if key not in shop.keys:
            if not self._cart():
                return self._redirect("/cart")
            if shop.price_changes:
                shop.price_changes -= 1
                return self._checkout(409)
            if self.form.get("expected_total") != str(self._total()):
                self._violation("합계가 다른 주문")
                return self._checkout(409)
            shop.keys[key] = str(uuid.uuid4())
            shop.orders.setdefault(self.email, []).append({"id": shop.keys[key], "total": self._total()})
            shop.carts[self.email] = {}
        self._redirect(f"/orders/{shop.keys[key]}")

    def _orders(self, order: str) -> None:
        if not self.email:
            return self._redirect("/login?next=%2Forders")
        mine = self.shop.orders.get(self.email, [])
        if order:
            if order not in [o["id"] for o in mine]:
                self._violation("없는 주문")
                return self._message(404)
            return self._page(200, f'<p class="back"><a href="/orders">주문 내역</a></p><code>{order}</code>')
        items = "".join(f'<li><a href="/orders/{o["id"]}"><span class="name">상품</span></a></li>' for o in mine[-10:])
        self._page(200, f'<ul class="orders">{items}</ul>')

    # --- 응답
    def _cookie(self, name: str, value: str) -> None:
        life = "Expires=Fri, 31 Dec 2100 00:00:00 GMT" if value else "Max-Age=0"
        self.cookies_out.append(f"{name}={value}; Path=/; {life}; HttpOnly; SameSite=Lax")

    def _message(self, code: int) -> None:
        self._page(code, '<div class="message"><h1>안내</h1></div>')

    def _page(self, code: int, content: str, query: str = "") -> None:
        if self.email:
            account = f'<span class="who">{self.email}</span><a href="/cart">장바구니</a><a href="/orders">주문 내역</a>'
            account += '<form method="post" action="/logout"><button>로그아웃</button></form>'
        else:
            here = escape("?" + urlencode({"next": self.path}))
            account = f'<a href="/cart">장바구니</a><a href="/login{here}">로그인</a><a href="/signup{here}">회원가입</a>'
        self._reply(code, f"""<!doctype html><html lang="ko"><head><meta charset="utf-8"><title>가짜</title></head><body>
<a class="skip" href="#main">본문으로 건너뛰기</a><a class="brand" href="/products">상점</a>
<form class="search" action="/products" role="search"><input type="search" name="q" value="{escape(query)}" maxlength="100"><button>검색</button></form>
<nav class="account">{account}</nav><main id="main">{content}</main></body></html>""")

    def _redirect(self, location: str) -> None:
        self._reply(303, "", location=location)

    def _reply(self, code: int, body: str, kind: str = "text/html; charset=utf-8", location: str = "") -> None:
        if getattr(self, "dropped", False):
            self.close_connection = True
            return
        self.shop.statuses[code] += 1
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("X-Request-ID", secrets.token_hex(16))
        if location:
            self.send_header("Location", location)
        for cookie in self.cookies_out:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    fake = FakeShop(8080)
    if "hang-after-add" in sys.argv:  # 첫 상품을 담은 뒤부터 모든 요청에 매달린다.
        def fault(method: str, path: str, count: int) -> None:
            if (method, path) == ("POST", "/cart/items"):
                threading.Timer(0.2, fake.hanging.set).start()

        fake.fault = fault
    fake.server.serve_forever()
