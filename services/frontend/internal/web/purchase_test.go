package web_test

import (
	"encoding/base64"
	"fmt"
	"net/http"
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

const (
	orderChanged = "가격이나 장바구니가 바뀌었습니다"
	orderUnknown = "주문이 접수되었는지 주문 내역에서 먼저 확인하세요"
)

// browser는 받은 쿠키를 다음 요청에 붙인다.
type browser struct {
	*env
	cookies map[string]string
}

func (e *env) browser() *browser { return &browser{e, map[string]string{}} }

func (b *browser) header() []string {
	var all []string
	for k, v := range b.cookies {
		all = append(all, k+"="+v)
	}
	if all == nil {
		return nil
	}
	return []string{"Cookie", strings.Join(all, "; ")}
}

func (b *browser) keep(r response) response {
	for _, c := range (&http.Response{Header: r.header}).Cookies() {
		if c.MaxAge < 0 {
			delete(b.cookies, c.Name)
		} else {
			b.cookies[c.Name] = c.Value
		}
	}
	return r
}

func (b *browser) open(path string) response {
	b.t.Helper()
	return b.keep(b.do("GET", path, b.header()...))
}

func (b *browser) submit(path string, form url.Values, header ...string) response {
	b.t.Helper()
	return b.keep(b.post(path, form, append(header, b.header()...)...))
}

func (b *browser) add(id string, quantity int) response {
	b.t.Helper()
	return b.submit("/cart/items", url.Values{"product_id": {id}, "quantity": {fmt.Sprint(quantity)}})
}

func (b *browser) mustAdd(id string, quantity int) {
	b.t.Helper()
	wantRedirect(b.t, b.add(id, quantity), "/cart")
}

func (b *browser) set(id string, quantity int) response {
	b.t.Helper()
	return b.submit("/cart/items/"+url.PathEscape(id), url.Values{"quantity": {fmt.Sprint(quantity)}})
}

func (b *browser) join(email string) {
	b.t.Helper()
	wantRedirect(b.t, b.submit("/signup", credentials(email, testPassword)), "/products")
}

// lines는 장바구니 화면의 상품과 수량이다. 예: "mug-white:2 brass-pen:1"
func (b *browser) lines() string {
	b.t.Helper()
	r := b.open("/cart")
	wantStatus(b.t, r, 200)
	var out []string
	for _, m := range regexp.MustCompile(`(?s)data-product-id="([^"]*)".*?name="quantity" value="(\d+)"`).FindAllStringSubmatch(r.body, -1) {
		out = append(out, m[1]+":"+m[2])
	}
	return strings.Join(out, " ")
}

func (b *browser) wantLines(want string) {
	b.t.Helper()
	if got := b.lines(); got != want {
		b.t.Errorf("장바구니 = %q, want %q", got, want)
	}
}

func hidden(t *testing.T, r response, name string) string {
	t.Helper()
	m := regexp.MustCompile(`name="` + name + `" value="([^"]*)"`).FindStringSubmatch(r.body)
	if m == nil {
		t.Fatalf("숨은 칸 %s가 없다\n%s", name, r.body)
	}
	return m[1]
}

func orderForm(t *testing.T, r response) url.Values {
	t.Helper()
	return url.Values{"idempotency_key": {hidden(t, r, "idempotency_key")}, "expected_total": {hidden(t, r, "expected_total")}}
}

// checkout은 주문 화면을 열고 그 화면의 입력값을 돌려준다.
func (b *browser) checkout() url.Values {
	b.t.Helper()
	r := b.open("/checkout")
	wantStatus(b.t, r, 200)
	return orderForm(b.t, r)
}

func cookieNamed(r response, name string) *http.Cookie {
	for _, c := range (&http.Response{Header: r.header}).Cookies() {
		if c.Name == name {
			return c
		}
	}
	return nil
}

func wantNoStore(t *testing.T, r response) {
	t.Helper()
	if got := r.header.Get("Cache-Control"); got != "no-store" {
		t.Errorf("Cache-Control = %q", got)
	}
}

func wantID(t *testing.T, r response) {
	t.Helper()
	wantBody(t, r, "요청 ID", r.header.Get("X-Request-ID"))
	wantNoBody(t, r, "secret detail", "rpc error", "127.0.0.1")
}

func TestDetailHasAddForm(t *testing.T) {
	t.Parallel()
	r := start(t, false, fakecatalog.Products()).get("/products/mug-white")
	wantBody(t, r, `method="post" action="/cart/items"`, `name="product_id" value="mug-white"`, `name="quantity" value="1"`,
		`min="1"`, `max="99"`, `aria-label="화이트 머그컵 수량"`, `aria-label="화이트 머그컵 장바구니에 담기"`, ">장바구니에 담기<", `href="/cart"`)
	wantNoBody(t, r, "주문 내역")
}

func TestGuestCart(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()

	r := b.open("/cart")
	wantStatus(t, r, 200)
	wantBody(t, r, "장바구니가 비어 있습니다")
	wantNoBody(t, r, "주문하기")
	wantNoStore(t, r)
	if r.header.Get("Set-Cookie") != "" || len(b.cart.Calls()) != 0 {
		t.Error("조회만으로 쿠키를 주거나 cart를 불렀다")
	}

	b.mustAdd("mug-white", 2)
	b.mustAdd("brass-pen", 1)
	b.mustAdd("mug-white", 1)
	r = b.open("/cart")
	wantBody(t, r, "화이트 머그컵", "12,000원", "36,000원", "황동 볼펜", "24,000원", "60,000원", `href="/checkout"`, "주문하기",
		`aria-label="화이트 머그컵 수량"`, `aria-label="화이트 머그컵 수량 변경"`, `aria-label="화이트 머그컵 빼기"`)
	wantNoBody(t, r, "<script")
	b.wantLines("mug-white:3 brass-pen:1")

	wantRedirect(t, b.set("mug-white", 5), "/cart")
	b.wantLines("mug-white:5 brass-pen:1")
	wantRedirect(t, b.set("mug-white", 0), "/cart")
	b.wantLines("brass-pen:1")
	wantRedirect(t, b.set("mug-white", 0), "/cart") // 이미 뺀 상품을 또 빼도 괜찮다.
	r = b.set("mug-white", 2)
	wantStatus(t, r, 404)
	wantBody(t, r, "장바구니에 없는 상품", `href="/cart"`)
}

func TestCartCookie(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	form := url.Values{"product_id": {"mug-white"}, "quantity": {"1"}}
	seen := map[string]bool{}
	check := func(r response, secure bool) string {
		t.Helper()
		wantRedirect(t, r, "/cart")
		c := cookieNamed(r, "cart")
		if c == nil {
			t.Fatal("cart 쿠키가 없다")
		}
		if raw, err := base64.RawURLEncoding.DecodeString(c.Value); err != nil || len(raw) != 32 {
			t.Errorf("토큰 형식: %d바이트, %v", len(raw), err)
		}
		if !c.HttpOnly || c.SameSite != http.SameSiteLaxMode || c.Path != "/" || c.Domain != "" || c.Secure != secure {
			t.Errorf("쿠키 속성 %s", r.header.Get("Set-Cookie"))
		}
		if d := time.Until(c.Expires) - 7*24*time.Hour; d < -time.Minute || d > time.Minute {
			t.Errorf("만료 %s", c.Expires)
		}
		return c.Value
	}
	for _, bad := range []string{"", "cart=", "cart=short", "cart=" + strings.Repeat("a", 44), "cart=" + strings.Repeat("!", 43), "cart=" + strings.Repeat("a", 42) + "="} {
		token := check(e.post("/cart/items", form, "Cookie", bad), false)
		if seen[token] || strings.Contains(bad, token) {
			t.Errorf("%q: 새 토큰이 아니다", bad)
		}
		seen[token] = true
	}
	token := check(e.post("/cart/items", form, "X-Forwarded-Proto", "https"), true)

	// 바꿀 때마다 같은 토큰의 만료를 늘리고, 조회로는 늘리지 않는다.
	cookie := "cart=" + token
	if check(e.post("/cart/items", form, "Cookie", cookie), false) != token ||
		check(e.post("/cart/items/mug-white", url.Values{"quantity": {"3"}}, "Cookie", cookie), false) != token {
		t.Error("토큰이 바뀌었다")
	}
	if r := e.do("GET", "/cart", "Cookie", cookie); r.header.Get("Set-Cookie") != "" {
		t.Error("조회로 쿠키를 바꿨다")
	}
	before := len(e.cart.Calls())
	wantBody(t, e.do("GET", "/cart", "Cookie", "cart=short"), "장바구니가 비어 있습니다")
	if len(e.cart.Calls()) != before {
		t.Error("형식이 틀린 토큰으로 cart를 불렀다")
	}
}

func TestCartRejectsBadInput(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	for _, q := range []string{"", "0", "-1", "100", "1.5", "abc", "99999999999999999999"} {
		r := b.submit("/cart/items", url.Values{"product_id": {"mug-white"}, "quantity": {q}})
		wantStatus(t, r, 400)
		wantBody(t, r, "수량")
	}
	for _, q := range []string{"", "-1", "100", "abc"} {
		wantStatus(t, b.submit("/cart/items/mug-white", url.Values{"quantity": {q}}), 400)
	}
	for _, id := range []string{"none", "", "a b", "a\x00", "\xff", strings.Repeat("a", 101)} {
		r := b.add(id, 1)
		wantStatus(t, r, 404)
		wantBody(t, r, "상품을 찾을 수 없습니다")
	}
	for _, id := range []string{"a%20b", "%ff", strings.Repeat("a", 101)} {
		wantStatus(t, b.submit("/cart/items/"+id, url.Values{"quantity": {"0"}}), 404)
	}
	if calls := b.cart.Calls(); len(calls) != 0 || len(b.cookies) != 0 {
		t.Errorf("잘못된 요청인데 cart 호출 %v, 쿠키 %d개", calls, len(b.cookies))
	}
	big := url.Values{"quantity": {strings.Repeat("1", 16<<10)}}
	for _, path := range []string{"/cart/items", "/cart/items/mug-white", "/orders"} {
		wantStatus(t, b.submit(path, big), 413)
	}
}

func TestCartLimits(t *testing.T) {
	t.Parallel()
	b := start(t, false, many(51)).browser()
	b.mustAdd("p-001", 98)
	r := b.add("p-001", 2)
	wantStatus(t, r, 409)
	wantBody(t, r, "99개", "50종류", `href="/cart"`)
	b.wantLines("p-001:98")
	for i := 2; i <= 50; i++ {
		b.mustAdd(fmt.Sprintf("p-%03d", i), 1)
	}
	wantStatus(t, b.add("p-051", 1), 409)
}

func TestMergeOnLogin(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	b := e.browser()
	b.mustAdd("mug-white", 2)
	guest := b.cookies["cart"]
	r := b.submit("/signup", credentials(testEmail, testPassword))
	wantRedirect(t, r, "/products")
	if c := cookieNamed(r, "cart"); c == nil || c.MaxAge >= 0 || c.Path != "/" {
		t.Errorf("합친 뒤 cart 쿠키를 지우지 않았다: %v", c)
	}
	b.wantLines("mug-white:2")
	b.mustAdd("brass-pen", 1)
	wantRedirect(t, b.set("brass-pen", 4), "/cart")
	if b.cookies["cart"] != "" {
		t.Error("로그인했는데 비회원 쿠키를 줬다")
	}
	old := e.browser()
	old.cookies["cart"] = guest
	old.wantLines("")

	// 다른 브라우저에서 담고 로그인하면 더해진다.
	other := e.browser()
	other.mustAdd("mug-white", 1)
	other.mustAdd("wood-tray", 1)
	wantRedirect(t, other.submit("/login", credentials(testEmail, testPassword)), "/products")
	other.wantLines("mug-white:3 brass-pen:4 wood-tray:1")
	b.wantLines("mug-white:3 brass-pen:4 wood-tray:1")

	// 쿠키가 없으면 합치지 않는다.
	before := len(e.cart.Calls())
	e.browser().join("second@test.invalid")
	if len(e.cart.Calls()) != before {
		t.Error("담은 것이 없는데 cart를 불렀다")
	}

	// 로그아웃하면 회원 장바구니가 보이지 않는다.
	b.submit("/logout", nil)
	b.wantLines("")
}

func TestMergeFailureIsRetried(t *testing.T) {
	t.Parallel()
	for name, retry := range map[string]func(*browser) response{
		"cart":     func(b *browser) response { return b.open("/cart") },
		"checkout": func(b *browser) response { return b.open("/checkout") },
		"add":      func(b *browser) response { return b.add("mug-white", 1) },
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			b := start(t, false, fakecatalog.Products()).browser()
			b.mustAdd("mug-white", 2)
			b.cart.SetDelay(10 * time.Second)
			began := time.Now()
			r := b.submit("/signup", credentials(testEmail, testPassword))
			if d := time.Since(began); d < 900*time.Millisecond || d > 2*time.Second {
				t.Errorf("응답까지 %s", d)
			}
			wantRedirect(t, r, "/products")
			if b.cookies["session"] == "" || b.cookies["cart"] == "" || cookieNamed(r, "cart") != nil {
				t.Fatal("로그인이 되지 않았거나 cart 쿠키를 바꿨다")
			}
			b.cart.SetDelay(0)
			b.cart.SetError(status.Error(codes.Unavailable, "secret detail"))
			r = retry(b)
			wantStatus(t, r, 503)
			wantID(t, r)
			if b.cookies["cart"] == "" {
				t.Fatal("합치지 못했는데 쿠키를 지웠다")
			}
			if calls := b.cart.Calls(); calls[len(calls)-1] != "MergeCart" {
				t.Errorf("합치지 못했는데 계속 진행했다: %v", calls)
			}
			b.cart.SetError(nil)
			if r = retry(b); r.status != 200 && r.status != 303 {
				t.Errorf("다시 합치기: %d", r.status)
			}
			if b.cookies["cart"] != "" {
				t.Error("합쳤는데 쿠키가 남았다")
			}
			want := "mug-white:2"
			if name == "add" {
				want = "mug-white:3"
			}
			b.wantLines(want)
		})
	}
}

// 로그인 여부를 모르면 비회원으로 여기지 않는다.
func TestPurchaseWithoutUser(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"stopped", "slow", "error"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			b := start(t, false, fakecatalog.Products()).browser()
			b.join(testEmail)
			b.mustAdd("mug-white", 1)
			form := b.checkout()
			b.cookies["cart"] = strings.Repeat("A", 43)
			carts, orders := len(b.cart.Calls()), b.order.Calls()
			switch how {
			case "stopped":
				b.users.Stop()
			case "slow":
				b.user.SetDelay(10 * time.Second)
			case "error":
				b.user.SetError(status.Error(codes.Internal, "secret detail"))
			}
			for name, r := range map[string]response{
				"cart": b.open("/cart"), "checkout": b.open("/checkout"), "orders": b.open("/orders"),
				"order": b.open("/orders/00000000-0000-4000-8000-000000000000"),
				"add":   b.add("mug-white", 1), "set": b.set("mug-white", 2), "remove": b.set("mug-white", 0), "create": b.submit("/orders", form),
			} {
				if r.status != 503 || r.header.Get("Set-Cookie") != "" {
					t.Errorf("%s: %d, Set-Cookie %q", name, r.status, r.header.Get("Set-Cookie"))
				}
				wantID(t, r)
				wantNoStore(t, r)
				wantNoBody(t, r, ">로그인<")
				if name == "create" && hidden(t, r, "idempotency_key") != form.Get("idempotency_key") {
					t.Error("다시 시도하는 키가 다르다")
				}
			}
			if len(b.cart.Calls()) != carts || b.order.Calls() != orders {
				t.Error("로그인 여부를 모르는데 cart나 order를 불렀다")
			}
			wantBody(t, b.open("/products"), `href="/cart"`)
		})
	}
}

func TestExpiredSessionIsGuest(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.cookies["session"] = "expired"
	b.mustAdd("mug-white", 1)
	if b.cookies["cart"] == "" {
		t.Fatal("비회원 쿠키가 없다")
	}
	b.wantLines("mug-white:1")
	if _, ok := b.cookies["session"]; ok {
		t.Error("만료된 세션 쿠키가 남았다")
	}
	b.cookies["session"] = "expired"
	wantRedirect(t, b.open("/checkout"), "/login?next=%2Fcheckout")
}

func TestOrderNeedsLogin(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.mustAdd("mug-white", 1)
	const id = "00000000-0000-4000-8000-000000000000"
	for path, to := range map[string]string{
		"/checkout": "/login?next=%2Fcheckout", "/orders": "/login?next=%2Forders",
		"/orders?page=2": "/login?next=%2Forders%3Fpage%3D2", "/orders/" + id: "/login?next=%2Forders%2F" + id,
	} {
		r := b.open(path)
		wantRedirect(t, r, to)
		wantNoStore(t, r)
	}
	wantRedirect(t, b.submit("/orders", url.Values{}), "/login?next=%2Fcheckout")
	if b.order.Calls() != 0 {
		t.Error("로그인하지 않았는데 order를 불렀다")
	}
	login := b.open("/login?next=%2Fcheckout")
	form := credentials(testEmail, testPassword)
	form.Set("next", hidden(t, login, "next"))
	wantRedirect(t, b.submit("/signup", form), "/checkout")
	wantBody(t, b.open("/checkout"), "화이트 머그컵", "12,000원")
}

var orderPath = regexp.MustCompile(`^/orders/[0-9a-f-]{36}$`)

func TestOrder(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	b := e.browser()
	b.join(testEmail)
	wantRedirect(t, b.open("/checkout"), "/cart") // 빈 장바구니
	r := b.open("/orders")
	wantStatus(t, r, 200)
	wantBody(t, r, "주문 내역이 없습니다")

	b.mustAdd("mug-white", 2)
	b.mustAdd("brass-pen", 1)
	r = b.open("/checkout")
	wantStatus(t, r, 200)
	wantBody(t, r, "화이트 머그컵", "24,000원", "황동 볼펜", "48,000원", "결제와 배송", `method="post" action="/orders"`, "주문하기", `href="/orders"`)
	wantNoStore(t, r)
	form := orderForm(t, r)
	if form.Get("expected_total") != "48000" {
		t.Errorf("expected_total = %q", form.Get("expected_total"))
	}
	if !regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`).MatchString(form.Get("idempotency_key")) {
		t.Errorf("idempotency_key = %q", form.Get("idempotency_key"))
	}
	if b.checkout().Get("idempotency_key") == form.Get("idempotency_key") {
		t.Error("화면을 다시 열었는데 키가 같다")
	}

	r = b.submit("/orders", form)
	wantStatus(t, r, 303)
	wantNoStore(t, r)
	to := r.header.Get("Location")
	if !orderPath.MatchString(to) {
		t.Fatalf("Location = %q", to)
	}
	wantRedirect(t, b.submit("/orders", form), to) // 같은 화면을 두 번 제출
	if b.order.Count() != 1 {
		t.Errorf("주문 수 = %d", b.order.Count())
	}
	b.wantLines("")

	// 주문한 뒤 상품이 바뀌어도 내역은 그대로다.
	e.catalog.SetProducts(nil)
	r = b.open(to)
	wantStatus(t, r, 200)
	wantBody(t, r, "주문 접수", "화이트 머그컵", "12,000원", "24,000원", "황동 볼펜", "48,000원", strings.TrimPrefix(to, "/orders/"))
	wantNoStore(t, r)
	r = b.open("/orders")
	wantBody(t, r, `href="`+to+`"`, "화이트 머그컵 외 1종", "48,000원", "주문 접수")
	wantNoStore(t, r)

	other := e.browser()
	other.join("other@test.invalid")
	theirs, none := other.open(to), other.open("/orders/00000000-0000-4000-8000-000000000000")
	for _, r := range []response{theirs, none} {
		wantStatus(t, r, 404)
		wantBody(t, r, "주문을 찾을 수 없습니다")
		wantNoStore(t, r)
	}
	if theirs.body != none.body {
		t.Error("다른 사용자의 주문과 없는 주문의 화면이 다르다")
	}
	before := e.order.Calls()
	for _, id := range []string{"x", "%ff", strings.Repeat("0", 36)} {
		wantStatus(t, other.open("/orders/"+id), 404)
	}
	if e.order.Calls() != before {
		t.Error("형식이 틀린 주문 ID로 order를 불렀다")
	}
}

func TestSameCheckoutSubmittedTogether(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	b.mustAdd("mug-white", 1)
	form, header := b.checkout(), b.header()
	var wg sync.WaitGroup
	got := make([]string, 5)
	for i := range got {
		wg.Go(func() { got[i] = b.post("/orders", form, header...).header.Get("Location") })
	}
	wg.Wait()
	if slices.Sort(got); !orderPath.MatchString(got[0]) || got[0] != got[4] || b.order.Count() != 1 {
		t.Errorf("이동 = %v, 주문 수 = %d", got, b.order.Count())
	}
}

func TestOrderAfterChange(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	b.mustAdd("mug-white", 1)
	form := b.checkout()

	b.catalog.SetProducts([]*catalogv1.Product{{Id: "mug-white", Name: "화이트 머그컵", PriceKrw: 13500}})
	r := b.submit("/orders", form)
	wantStatus(t, r, 409)
	wantBody(t, r, orderChanged, "13,500원", `role="alert"`)
	wantNoStore(t, r)
	again := orderForm(t, r)
	if again.Get("expected_total") != "13500" || again.Get("idempotency_key") == form.Get("idempotency_key") {
		t.Errorf("다시 확인할 값 = %v", again)
	}
	if b.order.Count() != 0 {
		t.Fatal("확인받지 않고 주문했다")
	}

	// 주문할 수 없게 된 장바구니는 장바구니 화면에서 알린다.
	b.catalog.SetProducts(nil)
	wantRedirect(t, b.submit("/orders", again), "/cart")
	b.catalog.SetProducts(fakecatalog.Products())
	wantStatus(t, b.set("mug-white", 0), 303)
	wantRedirect(t, b.submit("/orders", again), "/cart")

	// 바뀐 뒤의 화면을 만들지 못해도 주문이 접수되었을 수 있다고 말하지 않는다.
	b.order.SetError(status.Error(codes.Aborted, "secret detail"))
	b.carts.Stop()
	r = b.submit("/orders", again)
	wantStatus(t, r, 503)
	wantID(t, r)
	wantNoBody(t, r, orderUnknown)
	wantBody(t, r, `href="/checkout"`)
}

func TestOrderOutcomeUnknown(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"unavailable", "stopped", "slow"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			b := start(t, false, fakecatalog.Products()).browser()
			b.join(testEmail)
			b.mustAdd("mug-white", 1)
			form := b.checkout()
			switch how {
			case "unavailable":
				b.order.SetError(status.Error(codes.Unavailable, "secret detail"))
			case "stopped":
				b.orders.Stop()
			case "slow":
				b.order.SetDelay(20 * time.Second)
			}
			before, began := b.order.Calls(), time.Now()
			r := b.submit("/orders", form)
			d := time.Since(began)
			wantStatus(t, r, 503)
			wantID(t, r)
			wantBody(t, r, orderUnknown, `href="/orders"`, `method="post" action="/orders"`, "다시 시도")
			if got := orderForm(t, r); got.Encode() != form.Encode() {
				t.Errorf("다시 시도할 값 = %v, want %v", got, form)
			}
			if how == "slow" && (d < 5900*time.Millisecond || d > 7*time.Second) {
				t.Errorf("응답까지 %s", d)
			}
			if n := b.order.Calls() - before; n > 1 {
				t.Errorf("order 호출 = %d, 자동으로 다시 시도하면 안 된다", n)
			}
			if how != "stopped" {
				b.order.SetDelay(0)
				b.order.SetError(nil)
				if to := b.submit("/orders", orderForm(t, r)).header.Get("Location"); !orderPath.MatchString(to) {
					t.Errorf("다시 시도한 뒤 Location = %q", to)
				}
			}
		})
	}
}

func TestOrderRejectsBadForm(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	b.mustAdd("mug-white", 1)
	good := b.checkout()
	for name, values := range map[string][]string{
		"idempotency_key": {"", "x", strings.Repeat("0", 36)},
		"expected_total":  {"", "-1", "abc", "1.5", "99999999999999999999"},
	} {
		for _, v := range values {
			form := url.Values{"idempotency_key": good["idempotency_key"], "expected_total": good["expected_total"]}
			form.Set(name, v)
			r := b.submit("/orders", form)
			wantStatus(t, r, 400)
			wantBody(t, r, `href="/checkout"`)
		}
	}
	if b.order.Calls() != 0 {
		t.Error("형식이 틀렸는데 order를 불렀다")
	}
}

func TestDiscontinuedProduct(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	b.mustAdd("mug-white", 1)
	b.mustAdd("brass-pen", 1)
	b.catalog.SetProducts(slices.DeleteFunc(fakecatalog.Products(), func(p *catalogv1.Product) bool { return p.Id == "brass-pen" }))
	r := b.open("/cart")
	wantStatus(t, r, 200)
	wantBody(t, r, "판매하지 않는 상품", "12,000원", `action="/cart/items/brass-pen"`, " disabled")
	wantNoBody(t, r, `href="/checkout"`, "36,000원", "황동 볼펜")
	wantRedirect(t, b.open("/checkout"), "/cart")
	wantRedirect(t, b.set("brass-pen", 0), "/cart")
	r = b.open("/cart")
	wantBody(t, r, `href="/checkout"`)
	wantNoBody(t, r, "판매하지 않는 상품", " disabled")
}

func TestOrderPages(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	var newest string
	for range 12 {
		b.mustAdd("mug-white", 1)
		newest = b.submit("/orders", b.checkout()).header.Get("Location")
	}
	count := func(path string) (int, response) {
		r := b.open(path)
		wantStatus(t, r, 200)
		return len(regexp.MustCompile(`href="/orders/[0-9a-f-]{36}"`).FindAllString(r.body, -1)), r
	}
	n, first := count("/orders")
	if n != 10 {
		t.Errorf("첫 쪽 = %d개", n)
	}
	wantBody(t, first, newest, "1 / 2", `href="/orders?page=2"`)
	for _, page := range []string{"2", "9"} {
		n, r := count("/orders?page=" + page)
		if n != 2 {
			t.Errorf("page=%s: %d개", page, n)
		}
		wantBody(t, r, "2 / 2", `href="/orders?page=1"`)
		wantNoBody(t, r, newest)
	}
	for _, page := range []string{"0", "abc", "99999999999999999999"} {
		if n, _ := count("/orders?page=" + page); n != 10 {
			t.Errorf("page=%s: %d개", page, n)
		}
	}
}

func TestCrossOriginPurchaseIsRefused(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	b.mustAdd("mug-white", 1)
	form := b.checkout()
	form.Set("product_id", "mug-white")
	form.Set("quantity", "1")
	calls := func() int { return b.user.Calls() + b.catalog.Calls() + len(b.cart.Calls()) + b.order.Calls() }
	before := calls()
	for _, path := range []string{"/cart/items", "/cart/items/mug-white", "/orders"} {
		for _, h := range [][]string{{"Sec-Fetch-Site", "cross-site"}, {"Origin", "https://evil.example"}} {
			wantStatus(t, b.submit(path, form, h...), 403)
		}
	}
	if calls() != before {
		t.Error("거부한 요청으로 뒤 서비스를 불렀다")
	}
}

func TestShopWorksWithoutCartAndOrder(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"stopped", "slow"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			b := start(t, false, fakecatalog.Products()).browser()
			b.join(testEmail)
			b.mustAdd("mug-white", 1)
			limit := 500 * time.Millisecond
			if how == "stopped" {
				b.carts.Stop()
				b.orders.Stop()
			} else {
				limit = 2300 * time.Millisecond
				b.cart.SetDelay(10 * time.Second)
				b.order.SetDelay(10 * time.Second)
			}
			for _, path := range []string{"/products", "/products/mug-white"} {
				wantStatus(t, b.open(path), 200)
			}
			for path, title := range map[string]string{"/cart": "장바구니를", "/checkout": "장바구니를", "/orders": "주문 내역을",
				"/orders/00000000-0000-4000-8000-000000000000": "주문 내역을"} {
				began := time.Now()
				r := b.open(path)
				if d := time.Since(began); d > limit {
					t.Errorf("%s: 응답까지 %s", path, d)
				}
				wantStatus(t, r, 503)
				wantID(t, r)
				wantBody(t, r, title, `href="`+path+`"`)
				if !strings.Contains(b.logs.String(), r.header.Get("X-Request-ID")) {
					t.Error("로그에 요청 ID가 없다")
				}
			}
			before := len(b.cart.Calls())
			r := b.add("mug-white", 1)
			wantStatus(t, r, 503)
			wantID(t, r)
			wantBody(t, r, "담겼는지", `href="/cart"`)
			if n := len(b.cart.Calls()) - before; n > 1 {
				t.Errorf("담기 호출 = %d, 자동으로 다시 시도하면 안 된다", n)
			}
			wantStatus(t, b.set("mug-white", 3), 503)
		})
	}
}

func TestCartWithoutCatalog(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.mustAdd("mug-white", 1)
	b.grpc.Stop()
	before := len(b.cart.Calls())
	assertUnavailable(t, b.add("mug-white", 1))
	if len(b.cart.Calls()) != before {
		t.Error("상품을 확인하지 못했는데 담았다")
	}
	assertUnavailable(t, b.open("/cart"))
}

func TestEscapesPurchaseData(t *testing.T) {
	t.Parallel()
	const id = `x"><i>/?#%2e`
	b := start(t, false, []*catalogv1.Product{{Id: id, Name: `<b>x</b>"`, PriceKrw: 1000}}).browser()
	b.join(testEmail)
	b.mustAdd(id, 2)
	pages := []string{"/cart", "/checkout"}
	for _, path := range pages {
		r := b.open(path)
		wantStatus(t, r, 200)
		wantNoBody(t, r, "<b>x", "<i>")
		wantBody(t, r, "&lt;b&gt;x")
	}
	// 화면에 적힌 주소로 보내야 특수 문자가 있는 상품도 뺄 수 있다.
	m := regexp.MustCompile(`action="(/cart/items/[^"]+)"`).FindStringSubmatch(b.open("/cart").body)
	if m == nil {
		t.Fatal("수량을 바꿀 주소가 없다")
	}
	wantRedirect(t, b.submit(m[1], url.Values{"quantity": {"1"}}), "/cart")
	to := b.submit("/orders", b.checkout()).header.Get("Location")
	for _, path := range []string{to, "/orders"} {
		r := b.open(path)
		wantStatus(t, r, 200)
		wantNoBody(t, r, "<b>x")
		wantBody(t, r, "&lt;b&gt;x", "1,000원")
	}
	b.mustAdd(id, 1)
	b.catalog.SetProducts(nil)
	wantNoBody(t, b.open("/cart"), "<i>")
}

func TestNoCartTokenInTelemetry(t *testing.T) {
	t.Parallel()
	b := start(t, true, fakecatalog.Products()).browser()
	b.mustAdd("mug-white", 1)
	token := b.cookies["cart"]
	b.open("/cart")
	b.set("mug-white", 2)
	b.cart.SetError(status.Error(codes.Internal, "down"))
	b.open("/cart")
	b.add("mug-white", 1)
	b.set("mug-white", 1)
	b.join(testEmail)
	b.open("/cart")
	b.cart.SetError(nil)
	b.open("/cart")
	b.order.SetError(status.Error(codes.Internal, "down"))
	b.submit("/orders", b.checkout())
	b.open("/orders")
	b.waitSpans(25)

	all := b.logs.String() + b.metricDump()
	for _, s := range b.spans.Ended() {
		all += fmt.Sprintln(s.Name(), s.Attributes(), s.Events(), s.Status())
	}
	for _, secret := range []string{token, testEmail, b.cookies["session"]} {
		if secret == "" || strings.Contains(all, secret) {
			t.Errorf("로그, 추적, 지표에 %q가 남았다", secret)
		}
	}
	if !strings.Contains(all, "POST /cart/items/{id}") {
		t.Error("경로 틀이 기록되지 않았다")
	}
	// 뒤 서비스의 오류 문구에 토큰이 섞여 와도 로그에는 남기지 않는다.
	b.cart.SetError(status.Error(codes.Internal, "failed for "+token))
	b.cookies = map[string]string{"cart": token}
	b.open("/cart")
	if strings.Contains(b.logs.String(), token) {
		t.Error("오류 문구의 토큰이 로그에 남았다")
	}
}
