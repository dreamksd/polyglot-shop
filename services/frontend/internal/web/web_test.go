package web_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/propagation"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/metric/metricdata"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/sdk/trace/tracetest"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"polyglot-shop/frontend/internal/fakecart"
	"polyglot-shop/frontend/internal/fakecatalog"
	"polyglot-shop/frontend/internal/fakeorder"
	"polyglot-shop/frontend/internal/fakerecommendation"
	"polyglot-shop/frontend/internal/fakeuser"
	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
	recommendationv1 "polyglot-shop/frontend/internal/genproto/recommendationv1"
	userv1 "polyglot-shop/frontend/internal/genproto/userv1"
	"polyglot-shop/frontend/internal/telemetry"
	"polyglot-shop/frontend/internal/web"
)

var attrEncoder = attribute.DefaultEncoder()

type logBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *logBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}
func (l *logBuffer) String() string { l.mu.Lock(); defer l.mu.Unlock(); return l.b.String() }

type env struct {
	t       *testing.T
	url     string
	addr    string
	catalog *fakecatalog.Server
	grpc    *grpc.Server
	user    *fakeuser.Server
	users   *grpc.Server
	cart    *fakecart.Server
	carts   *grpc.Server
	order   *fakeorder.Server
	orders  *grpc.Server
	rec     *fakerecommendation.Server
	recs    *grpc.Server
	recAddr string
	logs    *logBuffer
	spans   *tracetest.SpanRecorder
	metrics *sdkmetric.ManualReader
}

type response struct {
	status int
	header http.Header
	body   string
}

func serveCatalog(t *testing.T, addr string, c *fakecatalog.Server) (*grpc.Server, string) {
	t.Helper()
	return serve(t, addr, func(s *grpc.Server) { catalogv1.RegisterProductCatalogServiceServer(s, c) })
}

func serveRecommendation(t *testing.T, addr string, r *fakerecommendation.Server) (*grpc.Server, string) {
	t.Helper()
	return serve(t, addr, func(s *grpc.Server) { recommendationv1.RegisterRecommendationServiceServer(s, r) })
}

func serve(t *testing.T, addr string, register func(*grpc.Server)) (*grpc.Server, string) {
	t.Helper()
	l, err := net.Listen("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	s := grpc.NewServer()
	register(s)
	go s.Serve(l)
	t.Cleanup(s.Stop)
	return s, l.Addr().String()
}

func dial(t *testing.T, addr string, p telemetry.Providers) *grpc.ClientConn {
	t.Helper()
	conn, err := web.Dial(addr, p)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return conn
}

func start(t *testing.T, tracing bool, products []*catalogv1.Product) *env {
	t.Helper()
	e := &env{t: t, catalog: fakecatalog.New(products), user: fakeuser.New(), logs: &logBuffer{}}
	e.grpc, e.addr = serveCatalog(t, "127.0.0.1:0", e.catalog)
	users, userAddr := serve(t, "127.0.0.1:0", func(s *grpc.Server) { userv1.RegisterUserServiceServer(s, e.user) })
	e.users = users

	providers := telemetry.Disabled()
	if tracing {
		e.spans = tracetest.NewSpanRecorder()
		e.metrics = sdkmetric.NewManualReader()
		providers = telemetry.Providers{
			Tracer:     sdktrace.NewTracerProvider(sdktrace.WithSpanProcessor(e.spans)),
			Meter:      sdkmetric.NewMeterProvider(sdkmetric.WithReader(e.metrics), telemetry.MetricViews()),
			Propagator: propagation.TraceContext{},
		}
	}
	catalog := catalogv1.NewProductCatalogServiceClient(dial(t, e.addr, providers))
	var cartAddr, orderAddr string
	e.cart = fakecart.New()
	e.carts, cartAddr = serve(t, "127.0.0.1:0", func(s *grpc.Server) { cartv1.RegisterCartServiceServer(s, e.cart) })
	// 가짜 order는 화면의 추적과 지표에 섞이지 않게 따로 연결한다.
	quiet := telemetry.Disabled()
	e.order = fakeorder.New(cartv1.NewCartServiceClient(dial(t, cartAddr, quiet)), catalogv1.NewProductCatalogServiceClient(dial(t, e.addr, quiet)))
	e.orders, orderAddr = serve(t, "127.0.0.1:0", func(s *grpc.Server) { orderv1.RegisterOrderServiceServer(s, e.order) })
	e.rec = fakerecommendation.New(products)
	e.recs, e.recAddr = serveRecommendation(t, "127.0.0.1:0", e.rec)
	h, err := web.New(web.Services{
		Catalog:        catalog,
		User:           userv1.NewUserServiceClient(dial(t, userAddr, providers)),
		Cart:           cartv1.NewCartServiceClient(dial(t, cartAddr, providers)),
		Order:          orderv1.NewOrderServiceClient(dial(t, orderAddr, providers)),
		Recommendation: recommendationv1.NewRecommendationServiceClient(dial(t, e.recAddr, providers)),
	}, telemetry.NewLogger(e.logs, "frontend"), providers)
	if err != nil {
		t.Fatal(err)
	}
	s := httptest.NewServer(h)
	t.Cleanup(s.Close)
	e.url = s.URL
	return e
}

func (e *env) do(method, path string, header ...string) response {
	e.t.Helper()
	return e.send(method, path, "", header...)
}

func (e *env) send(method, path, body string, header ...string) response {
	e.t.Helper()
	req, err := http.NewRequest(method, e.url+path, strings.NewReader(body))
	if err != nil {
		e.t.Fatal(err)
	}
	for i := 0; i+1 < len(header); i += 2 {
		req.Header.Set(header[i], header[i+1])
		if header[i] == "Host" {
			req.Host = header[i+1]
		}
	}
	res, err := http.DefaultTransport.RoundTrip(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	b, err := io.ReadAll(res.Body)
	if err != nil {
		e.t.Fatal(err)
	}
	r := response{res.StatusCode, res.Header, string(b)}
	if got := r.header.Get("Content-Security-Policy"); got != "default-src 'self'" {
		e.t.Errorf("%s %s: CSP = %q", method, path, got)
	}
	if got := r.header.Get("X-Content-Type-Options"); got != "nosniff" {
		e.t.Errorf("%s %s: nosniff = %q", method, path, got)
	}
	if !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(r.header.Get("X-Request-ID")) {
		e.t.Errorf("%s %s: X-Request-ID = %q", method, path, r.header.Get("X-Request-ID"))
	}
	return r
}

func (e *env) get(path string) response { e.t.Helper(); return e.do("GET", path) }

func wantStatus(t *testing.T, r response, want int) {
	t.Helper()
	if r.status != want {
		t.Fatalf("status = %d, want %d\n%s", r.status, want, r.body)
	}
}

func wantBody(t *testing.T, r response, parts ...string) {
	t.Helper()
	for _, p := range parts {
		if !strings.Contains(r.body, p) {
			t.Errorf("본문에 %q가 없다\n%s", p, r.body)
		}
	}
}

func many(n int) []*catalogv1.Product {
	var out []*catalogv1.Product
	for i := range n {
		out = append(out, &catalogv1.Product{Id: fmt.Sprintf("p-%03d", i+1), Name: fmt.Sprintf("상품 %d", i+1), PriceKrw: 1000})
	}
	return out
}

func TestRootRedirects(t *testing.T) {
	t.Parallel()
	r := start(t, false, fakecatalog.Products()).get("/")
	wantStatus(t, r, 302)
	if r.header.Get("Location") != "/products" {
		t.Errorf("Location = %q", r.header.Get("Location"))
	}
}

func TestList(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	r := e.get("/products")
	wantStatus(t, r, 200)
	wantBody(t, r, "화이트 머그컵", "12,000원", `data-product-id="mug-white"`, `href="/products/mug-white"`,
		`src="/static/products/mug-white.svg"`, `lang="ko"`, "width=device-width")
	if n := strings.Count(r.body, "data-product-id="); n != 12 {
		t.Errorf("상품 수 = %d", n)
	}
	if ct := r.header.Get("Content-Type"); ct != "text/html; charset=utf-8" {
		t.Errorf("Content-Type = %q", ct)
	}
}

func TestSearch(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	r := e.get("/products?q=" + url.QueryEscape("머그"))
	wantStatus(t, r, 200)
	if n := strings.Count(r.body, "data-product-id="); n != 1 {
		t.Errorf("상품 수 = %d", n)
	}
	wantBody(t, r, `value="머그"`)

	r = e.get("/products?q=" + url.QueryEscape(`<script>"'%_`))
	wantStatus(t, r, 200)
	wantBody(t, r, "&lt;script&gt;", "찾는 상품이 없습니다")
	if strings.Contains(r.body, "<script") {
		t.Error("검색어가 이스케이프되지 않았다")
	}
}

func TestSearchUnusualInput(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	for _, q := range []string{"%ff%fe", "%00", "%0a", "%20%20", "%zz"} {
		if r := e.get("/products?q=" + q); r.status != 200 {
			t.Errorf("q=%s: status = %d", q, r.status)
		}
	}
}

func TestQueryLength(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	wantStatus(t, e.get("/products?q="+url.QueryEscape(strings.Repeat("가", 100))), 200)
	before := e.catalog.Calls()
	r := e.get("/products?q=" + url.QueryEscape(strings.Repeat("가", 101)))
	wantStatus(t, r, 400)
	wantBody(t, r, "100자")
	if e.catalog.Calls() != before {
		t.Error("긴 검색어로 catalog를 불렀다")
	}
}

func TestPaging(t *testing.T) {
	t.Parallel()
	e := start(t, false, many(30))
	for page, first := range map[string]string{
		"": "p-001", "1": "p-001", "0": "p-001", "-3": "p-001", "abc": "p-001",
		"2": "p-013", "3": "p-025", "4": "p-025", "99999999999999999999": "p-001", "2147483647": "p-025",
	} {
		r := e.get("/products?page=" + page)
		wantStatus(t, r, 200)
		if i := strings.Index(r.body, "data-product-id="); i < 0 || !strings.HasPrefix(r.body[i:], `data-product-id="`+first+`"`) {
			t.Errorf("page=%q: 첫 상품이 %s가 아니다", page, first)
		}
	}
	r := e.get("/products?page=2&q=" + url.QueryEscape("상품"))
	wantBody(t, r, "page=1", "page=3", "q=%EC%83%81%ED%92%88", "2 / 3")
	if r := start(t, false, nil).get("/products?page=5"); r.status != 200 {
		t.Errorf("빈 목록: %d", r.status)
	}
}

func TestDetail(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	r := e.get("/products/mug-white")
	wantStatus(t, r, 200)
	wantBody(t, r, "화이트 머그컵", "12,000원", "주방", "매일 쓰기 좋은", `data-product-id="mug-white"`)
	r = e.get("/products/none")
	wantStatus(t, r, 404)
	wantBody(t, r, "상품을 찾을 수 없습니다")

	before := e.catalog.Calls()
	for _, id := range []string{"%ff", "%00", strings.Repeat("a", 500)} {
		wantStatus(t, e.get("/products/"+id), 404)
	}
	if e.catalog.Calls() != before {
		t.Error("잘못된 id로 catalog를 불렀다")
	}
}

func TestEscapesProductData(t *testing.T) {
	t.Parallel()
	e := start(t, false, []*catalogv1.Product{{Id: "x", Name: "<b>x</b>", Description: "<img src=x>", ImagePath: "javascript:alert(1)"}})
	for _, p := range []string{"/products", "/products/x"} {
		r := e.get(p)
		wantStatus(t, r, 200)
		if strings.Contains(r.body, "<b>x") || strings.Contains(r.body, "<img src=x>") || strings.Contains(r.body, "javascript:") {
			t.Errorf("%s: 상품 정보가 이스케이프되지 않았다", p)
		}
	}
}

func TestUnknownPathAndMethod(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	for _, p := range []string{"/nope", "/static/none.css", "/static/", "/static/products/", "/static/products"} {
		r := e.get(p)
		wantStatus(t, r, 404)
		wantBody(t, r, "페이지를 찾을 수 없습니다")
	}
	r := e.do("POST", "/products")
	wantStatus(t, r, 405)
	if r.header.Get("Allow") != "GET, HEAD" {
		t.Errorf("Allow = %q", r.header.Get("Allow"))
	}
	wantStatus(t, e.do("HEAD", "/products"), 200)
	e.get("//products") // 경로 정리 응답에도 공통 헤더가 있어야 한다.
}

func TestStatic(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	css := e.get("/static/style.css")
	wantStatus(t, css, 200)
	if !strings.HasPrefix(css.header.Get("Content-Type"), "text/css") {
		t.Errorf("Content-Type = %q", css.header.Get("Content-Type"))
	}
	if cc := css.header.Get("Cache-Control"); cc != "no-cache" {
		t.Errorf("Cache-Control = %q", cc)
	}
	if r := e.do("GET", "/static/style.css", "If-None-Match", css.header.Get("ETag")); r.status != 304 {
		t.Errorf("ETag 재검증 = %d", r.status)
	}
	for _, p := range fakecatalog.Products() {
		r := e.get(p.ImagePath)
		wantStatus(t, r, 200)
		if r.header.Get("Content-Type") != "image/svg+xml" {
			t.Errorf("%s: Content-Type = %q", p.Id, r.header.Get("Content-Type"))
		}
	}
}

func assertUnavailable(t *testing.T, r response) {
	t.Helper()
	wantStatus(t, r, 503)
	wantBody(t, r, "상품 정보를 불러오지 못했습니다", r.header.Get("X-Request-ID"))
}

func TestCatalogStoppedAndRecovered(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	wantStatus(t, e.get("/products"), 200)
	e.grpc.Stop()
	for _, p := range []string{"/products", "/products/mug-white"} {
		r := e.get(p)
		assertUnavailable(t, r)
		if strings.Contains(r.body, "127.0.0.1") || strings.Contains(r.body, "rpc error") {
			t.Error("내부 오류 문구가 노출됐다")
		}
		if !strings.Contains(e.logs.String(), r.header.Get("X-Request-ID")) {
			t.Error("로그에 요청 ID가 없다")
		}
	}
	wantStatus(t, e.get("/healthz"), 200)

	serveCatalog(t, e.addr, e.catalog)
	deadline := time.Now().Add(10 * time.Second)
	for e.get("/products").status != 200 {
		if time.Now().After(deadline) {
			t.Fatal("catalog가 돌아왔는데 회복하지 못했다")
		}
		time.Sleep(200 * time.Millisecond)
	}
}

func TestCatalogErrorAndTimeout(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	e.catalog.SetError(status.Error(codes.Internal, "secret detail"))
	r := e.get("/products")
	assertUnavailable(t, r)
	if strings.Contains(r.body, "secret") {
		t.Error("내부 오류 문구가 노출됐다")
	}
	e.catalog.SetError(nil)
	e.catalog.SetDelay(5 * time.Second)
	t.Run("timeout", func(t *testing.T) {
		for _, p := range []string{"/products", "/products/mug-white", "/healthz"} {
			t.Run(p, func(t *testing.T) {
				t.Parallel()
				e := *e
				e.t = t
				began := time.Now()
				r := e.get(p)
				d := time.Since(began)
				if p == "/healthz" {
					wantStatus(t, r, 200)
					return
				}
				assertUnavailable(t, r)
				if d < 1900*time.Millisecond || d > 3*time.Second {
					t.Errorf("응답까지 %s", d)
				}
			})
		}
	})
}

func TestTracingOffIgnoresClientTraceparent(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	const id = "4bf92f3577b34da6a3ce929d0e0e4736"
	r := e.do("GET", "/products", "traceparent", "00-"+id+"-00f067aa0ba902b7-01")
	if r.header.Get("X-Request-ID") == id {
		t.Error("외부에서 보낸 값을 요청 ID로 썼다")
	}
	if a, b := e.get("/products"), e.get("/products"); a.header.Get("X-Request-ID") == b.header.Get("X-Request-ID") {
		t.Error("요청 ID가 겹친다")
	}
}

func TestTracePropagation(t *testing.T) {
	t.Parallel()
	e := start(t, true, fakecatalog.Products())
	const outside = "4bf92f3577b34da6a3ce929d0e0e4736"
	// 외부에서 표본 제외(00)로 보내도 자체 trace를 새로 시작한다.
	r := e.do("GET", "/products/mug-white", "traceparent", "00-"+outside+"-00f067aa0ba902b7-00")
	id := r.header.Get("X-Request-ID")
	if id == outside {
		t.Error("외부 trace를 그대로 이어받았다")
	}
	if tp := e.catalog.Traceparent(); !strings.HasPrefix(tp, "00-"+id+"-") {
		t.Errorf("catalog가 받은 traceparent = %q, 요청 ID = %s", tp, id)
	}
	e.waitSpans(2)
	var names []string
	for _, s := range e.spans.Ended() {
		names = append(names, s.Name())
		if s.SpanContext().TraceID().String() != id {
			t.Errorf("span %s의 trace가 다르다", s.Name())
		}
	}
	if !strings.Contains(strings.Join(names, "|"), "GET /products/{id}") {
		t.Errorf("span 이름 = %v", names)
	}
	found := false
	for line := range strings.Lines(e.logs.String()) {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("JSON이 아닌 로그: %s", line)
		}
		for _, k := range []string{"time", "level", "msg", "service"} {
			if m[k] == nil {
				t.Errorf("로그에 %s가 없다: %s", k, line)
			}
		}
		found = found || (m["trace_id"] == id && m["span_id"] != nil)
	}
	if !found {
		t.Errorf("trace_id가 있는 로그가 없다\n%s", e.logs)
	}
}

func (e *env) waitSpans(n int) {
	e.t.Helper()
	for range 100 {
		if len(e.spans.Ended()) >= n {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	e.t.Fatalf("span이 %d개보다 적다", n)
}

func (e *env) collect() (rm metricdata.ResourceMetrics) {
	e.t.Helper()
	if err := e.metrics.Collect(context.Background(), &rm); err != nil {
		e.t.Fatal(err)
	}
	return rm
}

func (e *env) metricDump() string {
	e.t.Helper()
	b, err := json.Marshal(e.collect())
	if err != nil {
		e.t.Fatal(err)
	}
	return string(b)
}

func TestMetricCardinality(t *testing.T) {
	t.Parallel()
	e := start(t, true, fakecatalog.Products())
	for i := range 5 {
		e.do("GET", fmt.Sprintf("/products/none-%d", i), "Host", fmt.Sprintf("evil-%d.example", i))
		e.get(fmt.Sprintf("/wrong/%d", i))
		e.do(fmt.Sprintf("ODDMETHOD%d", i), "/products")
	}
	e.get("/products?q=" + url.QueryEscape("비밀검색어"))
	e.get("/static/style.css")
	e.get("/healthz")
	e.waitSpans(22)

	rm := e.collect()
	dump := e.metricDump()
	for _, bad := range []string{"evil-", "none-", "wrong", "ODDMETHOD", "비밀검색어", "healthz", "style.css"} {
		if strings.Contains(dump, bad) {
			t.Errorf("지표에 %q가 남았다", bad)
		}
	}
	names := map[string]bool{}
	for _, sm := range rm.ScopeMetrics {
		for _, m := range sm.Metrics {
			names[m.Name] = true
			t.Logf("지표 %s (%s)", m.Name, m.Unit)
			if h, ok := m.Data.(metricdata.Histogram[float64]); ok {
				for _, p := range h.DataPoints {
					t.Logf("    %s", p.Attributes.Encoded(attrEncoder))
				}
			}
			if m.Name == "http.server.request.duration" {
				if !strings.Contains(fmt.Sprint(m.Data), "/products/{id}") {
					t.Error("경로 틀이 지표에 없다")
				}
			}
		}
	}
	for _, want := range []string{"http.server.request.duration", "rpc.client.call.duration"} {
		if !names[want] {
			t.Errorf("지표 %s가 없다", want)
		}
	}
	if strings.Contains(e.logs.String(), "비밀검색어") {
		t.Error("검색어가 로그에 남았다")
	}
	for _, s := range e.spans.Ended() {
		for _, a := range s.Attributes() {
			if v, _ := url.QueryUnescape(a.Value.Emit()); strings.Contains(v, "비밀검색어") {
				t.Errorf("검색어가 추적에 남았다: %s", a.Key)
			}
		}
	}
}

func TestPanicBecomes500(t *testing.T) {
	t.Parallel()
	h, err := web.New(web.Services{}, slog.New(slog.DiscardHandler), telemetry.Disabled())
	if err != nil {
		t.Fatal(err)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest("GET", "/products", nil))
	if w.Code != 500 || !strings.Contains(w.Body.String(), w.Header().Get("X-Request-ID")) {
		t.Errorf("%d\n%s", w.Code, w.Body)
	}
}
