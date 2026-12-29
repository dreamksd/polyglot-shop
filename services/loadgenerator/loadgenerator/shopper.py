"""쇼핑하는 사람. 비회원은 둘러보고 담으며, 회원은 가입해 주문까지 한다."""

import random
import secrets
import time

from . import log
from .browser import Browser, RequestFailed
from .page import Form
from .session import Session

_CART_KINDS = 4  # 이보다 많이 담으면 뺀다. 오래 실행해도 장바구니가 계속 커지지 않는다.
_ORDER_TRIES = 3
_SIGN_UP_TRIES = 3
# 로그인 제한은 IP마다 15분에 50회다. 회원이 많을수록 드물게 해서 모두 합쳐 40회를 넘지 않게 한다.
_LOG_IN_SECONDS_PER_MEMBER = 30


def _shows_product(browser: Browser) -> str | None:
    return None if browser.page.form("/cart/items") else "담기 폼이 없음"


def _shows_products(browser: Browser) -> str | None:
    return None if browser.page.links_under("/products/") else "상품이 없음"


def _shows_member(browser: Browser) -> str | None:
    return None if browser.page.logged_in else "로그인한 화면이 아님"


def _shows_guest(browser: Browser) -> str | None:
    return "로그아웃되지 않음" if browser.page.logged_in else None


def _shows_checkout(browser: Browser) -> str | None:
    # 장바구니가 비었으면 장바구니로, 세션이 끝났으면 로그인으로 보낸다.
    return None if browser.page.form("/orders") or browser.path in ("/cart", "/login") else "주문 폼이 없음"


def _holds(product: str, quantity: str | None = None):
    def check(browser: Browser) -> str | None:
        if browser.status != 200:  # 더 담을 수 없음, 이미 뺀 상품 등의 안내 화면
            return None
        if product not in browser.page.cart:
            return "담은 상품이 장바구니에 없음"
        form = browser.page.quantities.get(product)
        if quantity and form and form.fields["quantity"] != quantity:
            return "바꾼 수량이 장바구니와 다름"
        return None

    return check


def _dropped(product: str):
    return lambda browser: "뺀 상품이 장바구니에 남음" if product in browser.page.cart else None


class Shopper:
    """비회원."""

    def __init__(self, browser: Browser, session: Session, rng: random.Random):
        self.browser, self.session, self.rng = browser, session, rng
        self._filled = False  # 장바구니에 상품이 남아 있을 수 있다.

    def visit(self) -> None:
        self.browser.open("/products", check=_shows_products)
        self._pick()
        self._add()
        if self._chance(0.5):
            self._change_quantity()

    def empty_cart(self) -> None:
        """담은 상품을 모두 뺀다. 쇼핑을 끝낼 때 쉬지 않고 부른다."""
        if not self._filled:
            return
        self.browser.open("/cart")
        while cart := self.browser.page.cart:
            product, form = next(iter(cart.items()))
            self.browser.submit(form, check=_dropped(product))
        self._filled = False

    def _chance(self, probability: float) -> bool:
        return self.rng.random() < probability

    def _pick(self) -> None:
        """상품 목록에서 시작해 상품 화면까지 간다."""
        if self._chance(0.4):
            self._search()
        elif (following := self.browser.page.link("/products", rel="next")) and self._chance(0.4):
            self.session.pause()
            self.browser.open(following, check=_shows_products)
        for _ in range(self.rng.randint(1, 2)):  # 두 번째는 추천 상품이 있을 때만 본다.
            if products := self.browser.page.links_under("/products/"):
                self.session.pause()
                self.browser.open(self.rng.choice(products), check=_shows_product)

    def _search(self) -> None:
        words = [word for name in self.browser.page.names for word in name.split()]
        form = self.browser.page.form("/products")
        if not (words and form):
            return
        self.session.pause()
        found = self._chance(0.9)
        word = self.rng.choice(words) if found else "없는상품"
        self.browser.submit(form, {"q": word}, check=_shows_products if found else None)
        if not self.browser.page.links_under("/products/"):
            self.session.pause()
            self.browser.open(self.browser.page.link("/products") or "/products", check=_shows_products)

    def _add(self) -> None:
        form = self.browser.page.form("/cart/items")
        if not form:
            return
        self.session.pause()
        self._filled = True
        # 409는 한 상품 99개나 50종류를 넘겨 담지 못했다는 안내다.
        self.browser.submit(
            form, {"quantity": str(self.rng.randint(1, 3))}, ok=(200, 409), check=_holds(form.fields["product_id"])
        )

    def _change_quantity(self) -> None:
        page = self.browser.page
        if len(page.cart) > _CART_KINDS:
            product, form = self.rng.choice(list(page.cart.items()))
            self.session.pause()
            self.browser.submit(form, check=_dropped(product))
        elif page.quantities:
            product, form = self.rng.choice(list(page.quantities.items()))
            quantity = str(self.rng.randint(1, 5))
            self.session.pause()
            # 404는 이미 장바구니에 없는 상품이라는 안내다.
            self.browser.submit(form, {"quantity": quantity}, ok=(200, 404), check=_holds(product, quantity))


class Member(Shopper):
    def __init__(self, browser: Browser, session: Session, rng: random.Random, number: int):
        super().__init__(browser, session, rng)
        # 이메일은 나중에 찾아 지울 수 있는 형식이다. 비밀번호는 메모리에만 있다.
        self._email = f"load-{session.config.run_id}-{number}@test.invalid"
        self._password = secrets.token_urlsafe(18)
        self._joined = False
        self._sign_ups = 0
        self._limited = False
        self._next_log_out = 0.0

    def visit(self) -> None:
        self.browser.open("/products", check=_shows_products)
        member = self._enter()
        if member:
            self.session.pause()
            self.browser.open(self.browser.page.link("/products") or "/products", check=_shows_products)
        for remaining in reversed(range(self.rng.randint(1, 2))):
            self._pick()
            self._add()
            if remaining:
                self.session.pause()
                self.browser.open(self.browser.page.link("/products") or "/products", check=_shows_products)
        if self._chance(0.3):
            self._change_quantity()
        if member and self._order():
            self._look_back()
            if self._chance(0.3):
                self._log_out()

    def _enter(self) -> bool:
        """가입하거나 다시 로그인한다. 로그인한 화면이면 True."""
        page = self.browser.page
        if page.logged_in:
            return True
        path = "/login" if self._joined else "/signup"
        href = page.link(path)
        if self._limited or not href or (not self._joined and self._sign_ups >= _SIGN_UP_TRIES):
            return False
        self.session.pause()
        self.browser.open(href)
        form = self.browser.page.form(path)
        if not form:
            return False
        self.session.pause()
        # 429는 IP마다 정해진 가입·로그인 제한이다. 409는 앞서 답을 받지 못한 가입이 처리되어 있다는 뜻이다.
        expected = (200, 429) if self._joined or not self._sign_ups else (200, 409, 429)
        if not self._joined:
            self._sign_ups += 1
        self.browser.send(form, {"email": self._email, "password": self._password}, ok=expected)
        if self.browser.status == 429:
            self._limited = True
            log.warn("가입·로그인 제한에 걸려 비회원으로 쇼핑함", route=path)
            return False
        if self.browser.status == 409:
            self._joined = True
            return False  # 다음 방문에서 로그인한다.
        if not self._joined and self.browser.location:
            self._joined = True
            self.session.sign_ups += 1
        self.browser.follow(_shows_member)
        return self.browser.page.logged_in

    def _order(self) -> bool:
        href = self.browser.page.link("/checkout")
        if not href:
            return False
        self.session.pause()
        self.browser.open(href, check=_shows_checkout)
        form = self.browser.page.form("/orders")
        for _ in range(_ORDER_TRIES):
            if not form:
                return False
            self.session.pause()
            form, placed = self._place(form)
            if placed:
                self.browser.follow()
                return True
        return False

    def _place(self, form: Form) -> tuple[Form | None, bool]:
        """주문을 보낸다. 다시 보낼 폼과 주문이 접수됐는지를 돌려준다."""
        try:
            # 409는 그사이 가격이나 장바구니가 바뀌었다는 화면이다. 새 합계와 새 키가 들어 있다.
            self.browser.send(form, ok=(200, 409))
        except RequestFailed:
            return form, False  # 접수됐는지 모르므로 같은 키로 다시 보낸다.
        if self.browser.status == 409:
            return self.browser.page.form("/orders"), False
        if self.browser.location.startswith("/orders/"):
            self.session.orders += 1
            return None, True
        self.browser.follow()  # 이미 비어 있는 장바구니
        return None, False

    def _look_back(self) -> None:
        """주문 상세에서 내역으로 가고, 가끔 지난 주문을 연다."""
        self.session.pause()
        self.browser.open("/orders", check=lambda b: None if b.page.links_under("/orders/") else "주문이 내역에 없음")
        if self._chance(0.5):
            self.session.pause()
            self.browser.open(self.rng.choice(self.browser.page.links_under("/orders/")))

    def _log_out(self) -> None:
        if time.monotonic() < self._next_log_out:
            return
        self.session.pause()
        self.browser.open("/cart")
        form = self.browser.page.form("/logout")
        if self.browser.page.cart or not form:
            return  # 상품을 남기고 나가면 끝낼 때 비울 수 없다.
        self._filled = False
        self._next_log_out = time.monotonic() + _LOG_IN_SECONDS_PER_MEMBER * self.session.config.members
        self.session.pause()
        self.browser.submit(form, check=_shows_guest)

