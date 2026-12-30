package web_test

import (
	"encoding/json"
	"html"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"polyglot-shop/frontend/internal/fakecatalog"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
)

func listPath(pairs ...string) string {
	v := url.Values{}
	for i := 0; i+1 < len(pairs); i += 2 {
		v.Set(pairs[i], pairs[i+1])
	}
	if len(v) == 0 {
		return "/products"
	}
	return "/products?" + v.Encode()
}

// shown은 화면에 나온 상품 id다.
func shown(r response) string {
	var ids []string
	for _, m := range regexp.MustCompile(`<li data-product-id="([^"]*)"`).FindAllStringSubmatch(r.body, -1) {
		ids = append(ids, m[1])
	}
	return strings.Join(ids, " ")
}

// wantLink는 본문에서 글자가 text인 링크의 주소와 선택 표시를 확인한다.
func wantLink(t *testing.T, r response, text, href string, on bool) {
	t.Helper()
	for _, m := range regexp.MustCompile(`<a (?:class="[^"]*" )?href="([^"]*)"([^>]*)>([^<]*)`).FindAllStringSubmatch(mainOf(r), -1) {
		if strings.TrimSpace(html.UnescapeString(m[3])) != text {
			continue
		}
		if got := html.UnescapeString(m[1]); got != href {
			t.Errorf("%s: 주소 = %s, want %s", text, got, href)
		}
		if got := strings.Contains(m[2], `aria-current="true"`); got != on {
			t.Errorf("%s: 선택 = %v", text, got)
		}
		return
	}
	t.Errorf("링크 %q가 없다\n%s", text, r.body)
}

// mainOf는 이동 경로를 뺀 본문이다.
func mainOf(r response) string {
	_, body, _ := strings.Cut(r.body, "<h1")
	return body
}

func TestFilters(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	for _, c := range []struct{ path, want string }{
		{listPath("category", "주방"), "glass-tumbler linen-apron mug-white wood-tray"},
		{listPath("brand", "하루그릇"), "ceramic-vase glass-tumbler mug-white"},
		{listPath("category", "주방", "brand", "하루그릇", "sort", "price-desc"), "glass-tumbler mug-white"},
		{listPath("price", "under-20000"), "glass-tumbler mug-white paper-notebook"},
		{listPath("price", "20000-30000"), "brass-pen canvas-bag ceramic-vase soy-candle wood-tray"},
		{listPath("price", "over-30000", "sort", "price-asc"), "linen-apron wall-clock knit-scarf desk-lamp"},
		{listPath("q", "컵", "category", "주방"), "mug-white"},
		{listPath("q", "컵", "category", "패션"), ""},
	} {
		r := e.get(c.path)
		wantStatus(t, r, 200)
		if got := shown(r); got != c.want {
			t.Errorf("%s: %s, want %s", c.path, got, c.want)
		}
	}
}

func TestPriceBandEdges(t *testing.T) {
	t.Parallel()
	var products []*catalogv1.Product
	for _, p := range []struct {
		id    string
		price int64
	}{{"a", 20000}, {"b", 20001}, {"c", 29999}, {"d", 30000}} {
		products = append(products, &catalogv1.Product{Id: p.id, Name: p.id, PriceKrw: p.price})
	}
	e := start(t, false, products)
	for band, want := range map[string]string{"under-20000": "a", "20000-30000": "b c", "over-30000": "d"} {
		if got := shown(e.get(listPath("price", band))); got != want {
			t.Errorf("%s: %s, want %s", band, got, want)
		}
	}
}

func TestUnknownConditionsAreIgnored(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	long := strings.Repeat("가", 101)
	for _, path := range []string{listPath("price", "cheap"), listPath("sort", "newest"), listPath("category", long),
		listPath("brand", long), listPath("category", "\x00"), "/products?category=&brand=&price=&sort="} {
		r := e.get(path)
		wantStatus(t, r, 200)
		if n := len(strings.Fields(shown(r))); n != 12 {
			t.Errorf("%s: 상품 수 = %d", path, n)
		}
		wantLink(t, r, "전체", "/products", true)
		wantLink(t, r, "인기순", "/products", true)
	}
	wantStatus(t, e.get(listPath("brand", strings.Repeat("가", 100))), 200)
}

func TestFilterLinks(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	r := e.get(listPath("q", "는", "category", "주방", "brand", "하루그릇", "price", "20000-30000", "sort", "price-asc", "page", "1"))
	wantStatus(t, r, 200)
	// 다른 조건과 정렬은 남고 쪽은 처음으로 간다.
	wantLink(t, r, "인테리어", listPath("q", "는", "category", "인테리어", "brand", "하루그릇", "price", "20000-30000", "sort", "price-asc"), false)
	wantLink(t, r, "3만원 이상", listPath("q", "는", "category", "주방", "brand", "하루그릇", "price", "over-30000", "sort", "price-asc"), false)
	wantLink(t, r, "높은가격순", listPath("q", "는", "category", "주방", "brand", "하루그릇", "price", "20000-30000", "sort", "price-desc"), false)
	// 고른 값은 다시 누르면 풀린다.
	wantLink(t, r, "주방", listPath("q", "는", "brand", "하루그릇", "price", "20000-30000", "sort", "price-asc"), true)
	wantLink(t, r, "하루그릇", listPath("q", "는", "category", "주방", "price", "20000-30000", "sort", "price-asc"), true)
	wantLink(t, r, "2만원~3만원", listPath("q", "는", "category", "주방", "brand", "하루그릇", "sort", "price-asc"), true)
	wantLink(t, r, "낮은가격순", listPath("q", "는", "category", "주방", "brand", "하루그릇", "price", "20000-30000", "sort", "price-asc"), true)
	wantLink(t, r, "전체", listPath("q", "는", "sort", "price-asc"), false)

	// 새로 검색하면 조건이 풀리도록 검색 폼에는 검색어만 있다.
	_, form, _ := strings.Cut(r.body, `action="/products"`)
	form, _, _ = strings.Cut(form, "</form>")
	if n := strings.Count(form, "name="); n != 1 || !strings.Contains(form, `name="q" value="는"`) {
		t.Errorf("검색 폼 = %s", form)
	}
}

func TestFacetCounts(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	r := e.get(listPath("category", "주방"))
	wantBody(t, r, `주방 <span class="count">4</span>`, `패션 <span class="count">2</span>`, `하루그릇 <span class="count">2</span>`)
	wantNoBody(t, r, "사각사각")

	// 아직 조건을 모르는 catalog에서는 빈 묶음을 보여주지 않는다.
	wantNoBody(t, start(t, false, many(3)).get("/products"), "<summary>")
}

func TestPagingKeepsConditions(t *testing.T) {
	t.Parallel()
	products := many(40)
	for _, p := range products {
		p.Category, p.Brand = "주방", "나무결"
	}
	e := start(t, false, products)
	all := []string{"q", "상품", "category", "주방", "brand", "나무결", "price", "under-20000", "sort", "price-asc"}
	r := e.get(listPath(append(all, "page", "2")...))
	wantLink(t, r, "이전", listPath(append(all, "page", "1")...), false)
	wantLink(t, r, "다음", listPath(append(all, "page", "3")...), false)
	wantBody(t, r, `rel="next"`, "2 / 4")
	wantLink(t, r, "높은가격순", listPath("q", "상품", "category", "주방", "brand", "나무결", "price", "under-20000", "sort", "price-desc"), false)
}

func TestNothingFoundOffersRelease(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	r := e.get(listPath("category", "문구", "brand", "온도담", "price", "over-30000", "sort", "price-asc"))
	wantStatus(t, r, 200)
	wantBody(t, r, "찾는 상품이 없습니다")
	wantLink(t, r, "문구 조건 풀기", listPath("brand", "온도담", "price", "over-30000", "sort", "price-asc"), false)
	wantLink(t, r, "온도담 조건 풀기", listPath("category", "문구", "price", "over-30000", "sort", "price-asc"), false)
	wantLink(t, r, "3만원 이상 조건 풀기", listPath("category", "문구", "brand", "온도담", "sort", "price-asc"), false)
	wantLink(t, r, "조건 모두 풀기", listPath("sort", "price-asc"), false)
	// 상품이 없어 catalog의 목록에서 빠진 값도 왼쪽에 고른 채로 남는다.
	wantLink(t, r, "문구", listPath("brand", "온도담", "price", "over-30000", "sort", "price-asc"), true)
	wantBody(t, r, `문구 <span class="count">0</span>`)

	r = e.get(listPath("category", "<b>x"))
	wantBody(t, r, "&lt;b&gt;x", "찾는 상품이 없습니다")
	wantNoBody(t, r, "<b>x")
	wantNoBody(t, e.get(listPath("q", "없는상품")), "조건 풀기", "조건 모두 풀기")
}

func TestHeadingAndCrumbs(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	for path, want := range map[string][]string{
		"/products":                {`>전체 상품 <b>12</b>개</h1>`, `<span aria-current="page">전체 상품</span>`, "<title>전체 상품 |"},
		listPath("category", "주방"): {`<b>‘주방’</b> 상품 <b>4</b>개</h1>`, `<span aria-current="page">주방</span>`, "<title>‘주방’ 상품 |"},
		listPath("category", "주방", "brand", "하루그릇"): {`<b>‘주방 · 하루그릇’</b> 상품 <b>2</b>개</h1>`},
		listPath("q", "머그"):                         {`<b>‘머그’</b> 검색 결과 <b>1</b>개</h1>`, `<span aria-current="page">검색</span>`},
		"/products/mug-white":                       {`<li><a href="/products?category=%EC%A3%BC%EB%B0%A9">주방</a></li>`, `<span aria-current="page">화이트 머그컵</span>`, "하루그릇"},
		"/cart":                                     {`<span aria-current="page">장바구니</span>`},
		"/login":                                    {`<span aria-current="page">로그인</span>`},
	} {
		wantBody(t, e.get(path), want...)
	}
}

func TestHeaderOnEveryPage(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	common := []string{`href="/cart"`, `href="/orders"`, ">주문 내역<", `href="/products?category=%ED%8C%A8%EC%85%98">패션</a>`,
		`href="/products?category=%EB%AC%B8%EA%B5%AC">문구</a>`, `role="search"`}
	for _, path := range []string{"/products", "/products/mug-white", "/cart", "/login", "/signup", "/nope"} {
		r := b.open(path)
		wantBody(t, r, append(common, "<span>로그인</span>", ">로그인</a>", ">회원가입</a>")...)
		wantNoBody(t, r, "내 정보", "로그아웃", "style=", "data:")
	}
	b.join(testEmail)
	for _, path := range []string{"/products", "/orders", "/cart"} {
		r := b.open(path)
		wantBody(t, r, append(common, "내 정보", testEmail+"</span>", "로그아웃")...)
	}
	menu := func(path string) string {
		_, m, _ := strings.Cut(b.open(path).body, `<nav class="menu"`)
		m, _, _ = strings.Cut(m, "</nav>")
		if strings.Count(m, "aria-current") > 1 {
			t.Errorf("%s: 고른 메뉴가 여럿이다", path)
		}
		_, m, _ = strings.Cut(m, `aria-current="page">`)
		m, _, _ = strings.Cut(m, "<")
		return m
	}
	for path, want := range map[string]string{"/products": "전체 상품", listPath("category", "패션"): "패션", listPath("q", "컵"): "", "/cart": ""} {
		if got := menu(path); got != want {
			t.Errorf("%s: 메뉴 = %q, want %q", path, got, want)
		}
	}
}

func TestIcons(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	for _, page := range []string{e.get("/products").body, e.get("/static/style.css").body} {
		for _, icon := range regexp.MustCompile(`/static/icons/[a-z]+\.svg`).FindAllString(page, -1) {
			wantStatus(t, e.get(icon), 200)
		}
	}
}

func (e *env) bestSellerWarnings() int {
	e.t.Helper()
	n := 0
	for line := range strings.Lines(e.logs.String()) {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			e.t.Fatal(err)
		}
		if m["msg"] == "best sellers request failed" {
			if m["level"] != "WARN" || m["code"] == nil || m["request_id"] == "" {
				e.t.Errorf("인기 순서 실패 로그 = %s", line)
			}
			n++
		}
	}
	return n
}

func TestPopularOrder(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	b.mustAdd("wood-tray", 1)
	b.mustAdd("mug-white", 3)
	wantStatus(t, b.submit("/orders", b.checkout()), 303)
	for _, path := range []string{listPath("sort", "price-asc"), listPath("sort", "price-desc"), "/products/mug-white"} {
		wantStatus(t, b.open(path), 200)
	}
	if n := len(b.order.BestSellerRequests()); n != 0 {
		t.Errorf("인기순이 아닌데 %d번 불렀다", n)
	}

	if got := shown(b.open("/products")); !strings.HasPrefix(got, "mug-white wood-tray brass-pen canvas-bag ") {
		t.Errorf("인기순 = %s", got)
	}
	if got := shown(b.open(listPath("category", "주방"))); got != "mug-white wood-tray glass-tumbler linen-apron" {
		t.Errorf("주방 인기순 = %s", got)
	}
	all := b.order.BestSellerRequests()
	if len(all) != 1 || all[0].GetLimit() != 100 {
		t.Errorf("인기 순서 요청 = %v", all)
	}
	if got := b.catalog.LastList().GetPopularIds(); !slices.Equal(got, []string{"mug-white", "wood-tray"}) {
		t.Errorf("popular_ids = %v", got)
	}
}

// order가 답하지 않아도 목록은 id 순서로 열리고, 처음 한 번만 최대 300ms 늦는다.
func TestListWithoutOrder(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"stopped", "hung", "unimplemented"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			e := start(t, false, fakecatalog.Products())
			switch how {
			case "stopped":
				e.orders.Stop()
			case "hung":
				e.order.SetDelay(time.Hour)
			case "unimplemented":
				e.order.SetError(status.Error(codes.Unimplemented, "secret detail"))
			}
			for i := range 4 {
				began := time.Now()
				r := e.get("/products")
				d := time.Since(began)
				wantStatus(t, r, 200)
				if got := shown(r); !strings.HasPrefix(got, "brass-pen canvas-bag ceramic-vase ") {
					t.Errorf("순서 = %s", got)
				}
				limit := 250 * time.Millisecond
				if i == 0 {
					limit = 600 * time.Millisecond
				}
				if d > limit {
					t.Errorf("%d번째 응답까지 %s", i+1, d)
				}
			}
			if n := e.bestSellerWarnings(); n != 1 {
				t.Errorf("실패 로그 = %d개", n)
			}
			if strings.Contains(e.logs.String(), "secret detail") {
				t.Error("뒤 서비스의 오류 문구가 로그에 남았다")
			}
		})
	}
}

func TestPopularOrderAskedOnceAtATime(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	e.order.SetDelay(100 * time.Millisecond)
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() { e.get("/products") })
	}
	wg.Wait()
	if n := len(e.order.BestSellerRequests()); n != 1 {
		t.Errorf("동시에 온 요청이 order를 %d번 불렀다", n)
	}
}
