"""가상 사용자 한 명의 브라우저. 쿠키를 지니고 이동을 따라가며, 요청마다 성공인지 판단해 Locust 통계에 남긴다."""

import re
from collections import Counter
from collections.abc import Callable, Mapping
from urllib.parse import unquote, urlencode, urljoin, urlsplit

from locust.contrib.fasthttp import FastHttpSession

from . import log
from .page import Form, Page

_MAX_REDIRECTS = 5
_LOGGED_FAILURES = 5  # 경로와 이유가 같은 실패를 로그에 남기는 횟수. 전체 수는 결과에 있다.
_ROUTES = {"/", "/products", "/cart", "/cart/items", "/checkout", "/orders", "/signup", "/login", "/logout"}
_ID_ROUTES = re.compile(r"(/products|/cart/items|/orders)/[^/]+")

# 화면을 보고 문제를 찾으면 이유를, 없으면 None을 돌려준다. 이유에는 화면의 내용을 넣지 않는다.
Check = Callable[["Browser"], str | None]


class RequestFailed(Exception):
    """실패로 센 요청. 문구에 요청 내용을 넣지 않는다."""


def route(path: str) -> str:
    """통계와 로그에 쓰는 경로. 상품, 주문, 검색어를 남기지 않는다."""
    path = path.partition("?")[0]
    if path in _ROUTES:
        return path
    match = _ID_ROUTES.fullmatch(path)
    return f"{match[1]}/{{id}}" if match else "기타"


class Browser:
    def __init__(self, client: FastHttpSession, origin: str, version: str, reported: Counter):
        self._client, self._origin = client, origin
        self._headers = {"User-Agent": f"polyglot-shop-loadgenerator/{version}", "Accept": "text/html"}
        # 오류 화면도 읽는다. 라이브러리가 오류로 처리하면 본문을 버리고, 보낸 내용을 예외에 담는다.
        client.client.valid_response_codes = frozenset(range(100, 600))
        self._reported = reported  # 모든 사용자가 함께 쓴다.
        self.path = ""
        self.status = 0
        self.location = ""  # 마지막 응답이 가리킨 곳. 이동이 아니면 비어 있다.
        self.page = Page()

    def open(self, href: str, ok: tuple[int, ...] = (200,), check: Check | None = None) -> None:
        self._send("GET", href, None, ok, check)
        self.follow(check)

    def submit(
        self, form: Form, values: Mapping[str, str] | None = None, ok: tuple[int, ...] = (200,), check: Check | None = None
    ) -> None:
        """폼의 숨은 칸은 그대로 두고 values만 채워 보낸 뒤 이동을 따라간다."""
        self.send(form, values, ok, check)
        self.follow(check)

    def send(
        self, form: Form, values: Mapping[str, str] | None = None, ok: tuple[int, ...] = (200,), check: Check | None = None
    ) -> None:
        fields = form.fields | dict(values or {})
        if form.method == "GET":
            self._send("GET", f"{form.action}?{urlencode(fields)}", None, ok, check)
        else:
            self._send("POST", form.action, fields, ok, check)

    def follow(self, check: Check | None = None) -> None:
        for _ in range(_MAX_REDIRECTS):
            if not self.location:
                return
            self._send("GET", self.location, None, (200,), check)
        if self.location:
            raise RequestFailed

    def _send(self, method: str, href: str, data: dict[str, str] | None, ok: tuple[int, ...], check: Check | None) -> None:
        name = route(href)
        headers = dict(self._headers)
        if method == "POST":  # 브라우저처럼 같은 출처에서 보냈음을 알린다.
            headers |= {"Origin": self._origin, "Sec-Fetch-Site": "same-origin"}
        self.status, self.location, self.page = 0, "", Page()
        with self._client.request(
            method, self._origin + href, name=name, data=data, headers=headers, allow_redirects=False, catch_response=True
        ) as response:
            problem = self._read(response, href, ok) or (check(self) if check and not self.location else None)
            if problem is None:
                response.success()
                return
            response.failure(problem)
            key = method, name, problem
            self._reported[key] += 1
            if self._reported[key] <= _LOGGED_FAILURES:
                request_id = (response.headers or {}).get("x-request-id")
                log.warn("요청 실패", method=method, route=name, reason=problem, request_id=request_id)
        raise RequestFailed

    def _read(self, response, href: str, ok: tuple[int, ...]) -> str | None:
        if error := response.request_meta["exception"]:
            return f"응답을 받지 못함: {type(error).__name__}"
        self.status, self.path = response.status_code, unquote(href.partition("?")[0])
        if self.status in (302, 303):
            target = urljoin(self._origin + href, response.headers.get("location") or "")
            parts = urlsplit(target)
            if f"{parts.scheme}://{parts.netloc}" != self._origin or target == self._origin + href:
                return "이동할 주소가 올바르지 않음"
            self.location = target.removeprefix(self._origin)
            return None
        if self.status not in ok:
            return f"상태 코드 {self.status}"
        self.page = Page(response.content.decode("utf-8", "replace"))
        return None
