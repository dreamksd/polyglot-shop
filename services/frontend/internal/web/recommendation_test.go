package web_test

import (
	"encoding/json"
	"net"
	"slices"
	"strings"
	"testing"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"polyglot-shop/frontend/internal/fakecatalog"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
)

const recommendedTitle = "함께 보면 좋은 상품"

// recommended는 추천 영역의 HTML이다. 영역이 없으면 빈 값이다.
func recommended(r response) string {
	_, after, found := strings.Cut(r.body, `<section class="recommended"`)
	if !found {
		return ""
	}
	section, _, _ := strings.Cut(after, "</section>")
	return section
}

func wantRecommended(t *testing.T, r response, count int) {
	t.Helper()
	wantStatus(t, r, 200)
	section := recommended(r)
	if !strings.Contains(section, recommendedTitle) {
		t.Fatalf("추천 영역이 없다\n%s", r.body)
	}
	if n := strings.Count(section, "data-product-id="); n != count {
		t.Errorf("추천 상품 수 = %d, want %d", n, count)
	}
}

func wantNotRecommended(t *testing.T, r response) {
	t.Helper()
	wantNoBody(t, r, recommendedTitle, `class="recommended"`)
}

// warnings는 추천 실패를 남긴 WARN 로그 수다.
func (e *env) warnings() int {
	e.t.Helper()
	n := 0
	for line := range strings.Lines(e.logs.String()) {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			e.t.Fatal(err)
		}
		if m["msg"] == "recommendation request failed" {
			if m["level"] != "WARN" || m["code"] == nil || m["request_id"] == nil || m["request_id"] == "" {
				e.t.Errorf("추천 실패 로그 = %s", line)
			}
			n++
		}
	}
	return n
}

func (e *env) wantAsked(ids ...string) {
	e.t.Helper()
	all := e.rec.Requests()
	if len(all) == 0 {
		e.t.Fatal("추천을 부르지 않았다")
	}
	last := all[len(all)-1]
	if !slices.Equal(last.GetProductIds(), ids) || last.GetLimit() != 4 {
		e.t.Errorf("추천 요청 = %v, want %v 4개", last, ids)
	}
}

func TestRecommendations(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()

	r := b.open("/products/mug-white")
	wantRecommended(t, r, 4)
	b.wantAsked("mug-white")
	section := recommended(r)
	for _, want := range []string{`href="/products/glass-tumbler"`, "유리 텀블러", "18,000원", `src="/static/products/glass-tumbler.svg"`} {
		if !strings.Contains(section, want) {
			t.Errorf("추천 영역에 %q가 없다\n%s", want, section)
		}
	}
	if strings.Contains(section, "mug-white") {
		t.Error("보고 있는 상품을 추천했다")
	}

	r = b.open("/cart")
	wantBody(t, r, "장바구니가 비어 있습니다")
	wantRecommended(t, r, 4)
	b.wantAsked()

	b.mustAdd("mug-white", 2)
	b.mustAdd("brass-pen", 1)
	r = b.open("/cart")
	wantRecommended(t, r, 4)
	wantNoStore(t, r)
	b.wantAsked("mug-white", "brass-pen")

	b.rec.SetProducts(fakecatalog.Products()[:3]) // brass-pen을 빼면 둘만 남는다.
	wantRecommended(t, b.open("/cart"), 2)
	if b.warnings() != 0 {
		t.Error("성공했는데 실패로 기록했다")
	}
}

func TestRecommendationsOnlyOnDetailAndCart(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.join(testEmail)
	b.mustAdd("mug-white", 1)
	form := b.checkout()
	wantNotRecommended(t, b.open("/checkout"))
	form.Set("expected_total", "1")
	wantNotRecommended(t, b.submit("/orders", form)) // 409로 다시 보여주는 주문 확인 화면
	wantNotRecommended(t, b.open("/products"))
	wantNotRecommended(t, b.open("/orders"))
	if n := len(b.rec.Requests()); n != 0 {
		t.Errorf("추천이 없는 화면에서 %d번 불렀다", n)
	}

	r := b.open("/products/none")
	wantStatus(t, r, 404)
	wantNotRecommended(t, r)
	b.cart.SetError(status.Error(codes.Internal, "down"))
	r = b.open("/cart")
	wantStatus(t, r, 503)
	wantNotRecommended(t, r)
}

func TestRecommendationsEscapeAndEmpty(t *testing.T) {
	t.Parallel()
	b := start(t, false, fakecatalog.Products()).browser()
	b.rec.SetProducts([]*catalogv1.Product{{Id: `x"><i>`, Name: "<b>x</b>", ImagePath: "javascript:alert(1)", PriceKrw: 1000}})
	for _, path := range []string{"/products/mug-white", "/cart"} {
		r := b.open(path)
		wantRecommended(t, r, 1)
		wantBody(t, r, "&lt;b&gt;x")
		wantNoBody(t, r, "<b>x", "<i>", "javascript:")
	}
	b.rec.SetProducts(nil)
	for _, path := range []string{"/products/mug-white", "/cart"} {
		r := b.open(path)
		wantStatus(t, r, 200)
		wantNotRecommended(t, r)
	}
	if b.warnings() != 0 {
		t.Error("추천할 상품이 없는 것을 실패로 기록했다")
	}
}

// 추천 조회가 상품 조회 시간에 더해지지 않아야 한다.
func TestRecommendationsRunAlongsideCatalog(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	e.catalog.SetDelay(400 * time.Millisecond)
	e.rec.SetDelay(400 * time.Millisecond)
	began := time.Now()
	wantRecommended(t, e.get("/products/mug-white"), 4)
	if d := time.Since(began); d > 700*time.Millisecond {
		t.Errorf("응답까지 %s", d)
	}
}

// 없는 상품이면 추천을 기다리지 않는다. 그렇게 취소한 요청은 추천 서비스의 실패가 아니다.
func TestUnknownProductDoesNotWaitForRecommendations(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	e.rec.SetDelay(10 * time.Second)
	began := time.Now()
	wantStatus(t, e.get("/products/none"), 404)
	if d := time.Since(began); d > 300*time.Millisecond {
		t.Errorf("응답까지 %s", d)
	}
	e.rec.SetDelay(0)
	wantRecommended(t, e.get("/products/mug-white"), 4)
	if e.warnings() != 0 {
		t.Error("취소한 요청을 실패로 기록했다")
	}
}

// 추천 서비스가 오래 멈춰 있어도 첫 화면만 최대 500ms 늦고 그 뒤로는 기다리지 않으며, 돌아오면 다시 보인다.
func TestPagesStayFastWithoutRecommendation(t *testing.T) {
	t.Parallel()
	for _, path := range []string{"/products/mug-white", "/cart"} {
		for _, how := range []string{"refused", "no handshake", "hung", "unavailable"} {
			t.Run(path+" "+how, func(t *testing.T) {
				t.Parallel()
				b := start(t, false, fakecatalog.Products()).browser()
				b.mustAdd("mug-white", 1)
				recover := func() {}
				switch how {
				case "refused": // 컨테이너가 멈춰 연결을 거부한다.
					b.recs.Stop()
					recover = func() { serveRecommendation(t, b.recAddr, b.rec) }
				case "no handshake": // 연결은 받지만 아무 말이 없다.
					b.recs.Stop()
					l, err := net.Listen("tcp", b.recAddr)
					if err != nil {
						t.Fatal(err)
					}
					t.Cleanup(func() { l.Close() })
					recover = func() { l.Close(); serveRecommendation(t, b.recAddr, b.rec) }
				case "hung": // 이미 맺은 연결에서 답이 없다.
					wantRecommended(t, b.open(path), 4)
					b.rec.SetDelay(time.Hour)
					recover = func() { b.rec.SetDelay(0) }
				case "unavailable":
					b.rec.SetError(status.Error(codes.Unavailable, "secret detail"))
					recover = func() { b.rec.SetError(nil) }
				}
				// 다시 확인하는 간격(3초)을 넘겨 그때도 화면이 늦지 않은지 본다.
				for i := range 14 {
					began := time.Now()
					r := b.open(path)
					d := time.Since(began)
					wantStatus(t, r, 200)
					wantBody(t, r, "화이트 머그컵")
					wantNotRecommended(t, r)
					limit := 350 * time.Millisecond
					if i == 0 {
						limit = 800 * time.Millisecond
					}
					if d > limit {
						t.Errorf("%d번째 응답까지 %s", i+1, d)
					}
					time.Sleep(300 * time.Millisecond)
				}
				// 첫 실패와 다시 확인한 실패는 남기되 화면마다 남기지는 않는다.
				if n := b.warnings(); n < 2 || n > 4 {
					t.Errorf("실패 로그 = %d개", n)
				}
				if strings.Contains(b.logs.String(), "secret detail") {
					t.Error("뒤 서비스의 오류 문구가 로그에 남았다")
				}
				recover()
				for deadline := time.Now().Add(10 * time.Second); recommended(b.open(path)) == ""; time.Sleep(200 * time.Millisecond) {
					if time.Now().After(deadline) {
						t.Fatal("추천 서비스가 돌아왔는데 회복하지 못했다")
					}
				}
			})
		}
	}
}

// 바로 돌아오는 오류는 화면을 늦추지 않으므로 다음 화면에서 곧바로 다시 부른다.
func TestRecommendationFastError(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	e.rec.SetError(status.Error(codes.Internal, "secret detail"))
	r := e.get("/products/mug-white")
	wantStatus(t, r, 200)
	wantNotRecommended(t, r)
	wantNoBody(t, r, "secret detail")
	if e.warnings() != 1 {
		t.Errorf("실패 로그 = %d개", e.warnings())
	}
	e.rec.SetError(nil)
	wantRecommended(t, e.get("/products/mug-white"), 4)
}
