"""화면에서 링크와 폼을 읽는다."""

from dataclasses import dataclass, field
from html.parser import HTMLParser
from urllib.parse import unquote

_ITEM = "/cart/items/"


@dataclass
class Form:
    method: str
    action: str
    fields: dict[str, str] = field(default_factory=dict)  # 화면에 채워진 값
    types: dict[str, str] = field(default_factory=dict)


class Page(HTMLParser):
    def __init__(self, html: str = ""):
        super().__init__(convert_charrefs=True)
        self.links: list[tuple[str, str]] = []  # (주소, rel)
        self.forms: list[Form] = []
        self.names: list[str] = []  # 진열된 상품의 이름
        self._form: Form | None = None
        self._naming = False
        self.feed(html)
        self.close()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        a = {name: value or "" for name, value in attrs}
        if tag == "a" and "href" in a:
            self.links.append((a["href"], a.get("rel", "")))
        elif tag == "form":
            self._form = Form(a.get("method", "get").upper(), a.get("action", ""))
            self.forms.append(self._form)
        elif tag == "input" and self._form and a.get("name"):
            self._form.fields[a["name"]] = a.get("value", "")
            self._form.types[a["name"]] = a.get("type", "text")
        elif tag == "span" and a.get("class") == "name":
            self._naming = True
            self.names.append("")

    def handle_endtag(self, tag: str) -> None:
        if tag == "form":
            self._form = None
        elif tag == "span":
            self._naming = False

    def handle_data(self, data: str) -> None:
        if self._naming:
            self.names[-1] += data

    def link(self, path: str, rel: str = "") -> str | None:
        """path로 가는 첫 링크. 물음표 뒤는 비교하지 않는다."""
        return next((href for href, r in self.links if href.partition("?")[0] == path and (not rel or r == rel)), None)

    def links_under(self, prefix: str) -> list[str]:
        return list(dict.fromkeys(href for href, _ in self.links if href.startswith(prefix) and href != prefix))

    def form(self, action: str) -> Form | None:
        return next((f for f in self.forms if f.action == action), None)

    @property
    def logged_in(self) -> bool:
        return self.form("/logout") is not None

    @property
    def cart(self) -> dict[str, Form]:
        """장바구니의 상품 ID와 빼기 폼."""
        return self._items("hidden")

    @property
    def quantities(self) -> dict[str, Form]:
        """장바구니의 상품 ID와 수량 변경 폼. 판매하지 않는 상품에는 없다."""
        return self._items("number")

    def _items(self, kind: str) -> dict[str, Form]:
        return {
            unquote(f.action.removeprefix(_ITEM)): f
            for f in self.forms
            if f.action.startswith(_ITEM) and f.types.get("quantity") == kind
        }
