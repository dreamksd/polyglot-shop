package app_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/status"

	"polyglot-shop/productcatalog/internal/app"
	catalogv1 "polyglot-shop/productcatalog/internal/genproto/catalogv1"
	"polyglot-shop/productcatalog/internal/telemetry"
)

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

type instance struct {
	catalog catalogv1.ProductCatalogServiceClient
	health  healthpb.HealthClient
	logs    *syncBuffer
	stop    func() error // 종료를 요청하고 Run의 결과를 기다린다.
}

func databaseURL(t *testing.T) *url.URL {
	t.Helper()
	raw := os.Getenv("TEST_DATABASE_URL")
	if raw == "" {
		t.Fatal("TEST_DATABASE_URL이 필요합니다. services/productcatalog/test.sh로 실행하세요")
	}
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatal("TEST_DATABASE_URL 형식이 올바르지 않습니다")
	}
	return u
}

func startApp(t *testing.T, dbURL string) *instance {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	logs := &syncBuffer{}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- app.Run(ctx, app.Config{
			DatabaseURL:    dbURL,
			Listener:       l,
			Version:        "test-sha",
			ConnectTimeout: 30 * time.Second,
		}, telemetry.NewLogger(logs))
	}()
	var once sync.Once
	var result error
	stop := func() error {
		once.Do(func() {
			cancel()
			select {
			case result = <-done:
			case <-time.After(10 * time.Second):
				result = fmt.Errorf("10초 안에 종료되지 않음")
			}
		})
		return result
	}
	t.Cleanup(func() { _ = stop() })

	conn, err := grpc.NewClient(l.Addr().String(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return &instance{
		catalog: catalogv1.NewProductCatalogServiceClient(conn),
		health:  healthpb.NewHealthClient(conn),
		logs:    logs,
		stop:    stop,
	}
}

func (i *instance) waitHealth(t *testing.T, service string, want healthpb.HealthCheckResponse_ServingStatus) {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	var last string
	for time.Now().Before(deadline) {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		r, err := i.health.Check(ctx, &healthpb.HealthCheckRequest{Service: service})
		cancel()
		if err == nil && r.Status == want {
			return
		}
		last = fmt.Sprintf("%v %v", r.GetStatus(), err)
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("health(%q)가 %v가 되지 않음. 마지막: %s\n로그:\n%s", service, want, last, i.logs)
}

func running(t *testing.T) *instance {
	t.Helper()
	i := startApp(t, databaseURL(t).String())
	i.waitHealth(t, "", healthpb.HealthCheckResponse_SERVING)
	return i
}

func ids(ps []*catalogv1.Product) string {
	out := make([]string, len(ps))
	for i, p := range ps {
		out[i] = p.Id
	}
	return strings.Join(out, ",")
}

func TestListProducts(t *testing.T) {
	c := running(t).catalog
	const all = "brass-pen,canvas-bag,ceramic-vase,desk-lamp,glass-tumbler,knit-scarf," +
		"linen-apron,mug-white,paper-notebook,soy-candle,wall-clock,wood-tray"
	tests := []struct {
		name  string
		req   *catalogv1.ListProductsRequest
		ids   string
		total int32
	}{
		{"기본", &catalogv1.ListProductsRequest{}, all, 12},
		{"마지막 쪽", &catalogv1.ListProductsRequest{Limit: 5, Offset: 10}, "wall-clock,wood-tray", 12},
		{"범위 밖", &catalogv1.ListProductsRequest{Offset: 100}, "", 12},
		{"상한 100", &catalogv1.ListProductsRequest{Limit: 100}, all, 12},
		{"이름 검색", &catalogv1.ListProductsRequest{Query: "머그"}, "mug-white", 1},
		{"퍼센트", &catalogv1.ListProductsRequest{Query: "%"}, "", 0},
		{"밑줄", &catalogv1.ListProductsRequest{Query: "_"}, "", 0},
		{"역슬래시", &catalogv1.ListProductsRequest{Query: `\`}, "", 0},
		{"따옴표", &catalogv1.ListProductsRequest{Query: `' OR '1'='1`}, "", 0},
		{"HTML", &catalogv1.ListProductsRequest{Query: "<script>"}, "", 0},
		{"한글 100자", &catalogv1.ListProductsRequest{Query: strings.Repeat("가", 100)}, "", 0},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r, err := c.ListProducts(t.Context(), tt.req)
			if err != nil {
				t.Fatal(err)
			}
			if got := ids(r.Products); got != tt.ids || r.Total != tt.total {
				t.Errorf("ids=%q total=%d, 기대 ids=%q total=%d", got, r.Total, tt.ids, tt.total)
			}
		})
	}
}

func TestSearchDescription(t *testing.T) {
	c := running(t).catalog
	p, err := c.GetProduct(t.Context(), &catalogv1.GetProductRequest{Id: "desk-lamp"})
	if err != nil {
		t.Fatal(err)
	}
	r, err := c.ListProducts(t.Context(), &catalogv1.ListProductsRequest{Query: p.Description})
	if err != nil {
		t.Fatal(err)
	}
	if ids(r.Products) != "desk-lamp" {
		t.Errorf("설명 검색 결과 = %q", ids(r.Products))
	}
}

func TestInvalidArguments(t *testing.T) {
	c := running(t).catalog
	list := func(r *catalogv1.ListProductsRequest) func(context.Context) error {
		return func(ctx context.Context) error { _, err := c.ListProducts(ctx, r); return err }
	}
	batch := func(ids []string) func(context.Context) error {
		return func(ctx context.Context) error {
			_, err := c.BatchGetProducts(ctx, &catalogv1.BatchGetProductsRequest{Ids: ids})
			return err
		}
	}
	tests := map[string]func(context.Context) error{
		"limit=101": list(&catalogv1.ListProductsRequest{Limit: 101}),
		"limit=-1":  list(&catalogv1.ListProductsRequest{Limit: -1}),
		"offset=-1": list(&catalogv1.ListProductsRequest{Offset: -1}),
		"101자 검색어":  list(&catalogv1.ListProductsRequest{Query: strings.Repeat("가", 101)}),
		"NUL 검색어":   list(&catalogv1.ListProductsRequest{Query: "a\x00b"}),
		"101개 id":   batch(make([]string, 101)),
		"NUL 묶음 id": batch([]string{"a\x00"}),
		"NUL 상세 id": func(ctx context.Context) error {
			_, err := c.GetProduct(ctx, &catalogv1.GetProductRequest{Id: "a\x00"})
			return err
		},
	}
	for name, call := range tests {
		t.Run(name, func(t *testing.T) {
			if err := call(t.Context()); status.Code(err) != codes.InvalidArgument {
				t.Errorf("err = %v, 기대 InvalidArgument", err)
			}
		})
	}
}

func TestGetProduct(t *testing.T) {
	c := running(t).catalog
	p, err := c.GetProduct(t.Context(), &catalogv1.GetProductRequest{Id: "mug-white"})
	if err != nil {
		t.Fatal(err)
	}
	if p.Id != "mug-white" || p.Name != "화이트 머그컵" || p.Category != "주방" ||
		p.PriceKrw != 12000 || p.ImagePath != "/static/products/mug-white.svg" || p.Description == "" {
		t.Errorf("상품 = %v", p)
	}
	_, err = c.GetProduct(t.Context(), &catalogv1.GetProductRequest{Id: "none"})
	if status.Code(err) != codes.NotFound {
		t.Errorf("err = %v, 기대 NotFound", err)
	}
}

func TestBatchGetProducts(t *testing.T) {
	c := running(t).catalog
	hundred := make([]string, 100)
	for i := range hundred {
		hundred[i] = "mug-white"
	}
	for name, tt := range map[string]struct {
		ids  []string
		want string
	}{
		"없는 id 제외": {[]string{"mug-white", "none"}, "mug-white"},
		"빈 목록":     {nil, ""},
		"중복 100개":  {hundred, "mug-white"},
	} {
		t.Run(name, func(t *testing.T) {
			r, err := c.BatchGetProducts(t.Context(), &catalogv1.BatchGetProductsRequest{Ids: tt.ids})
			if err != nil {
				t.Fatal(err)
			}
			if ids(r.Products) != tt.want {
				t.Errorf("결과 = %q, 기대 %q", ids(r.Products), tt.want)
			}
		})
	}
}

func TestDatabaseOutageAndRecovery(t *testing.T) {
	u := databaseURL(t)
	proxy := newDBProxy(t, u.Host)
	u.Host = proxy.addr
	i := startApp(t, u.String())
	const name = "shop.catalog.v1.ProductCatalogService"
	i.waitHealth(t, "", healthpb.HealthCheckResponse_SERVING)
	i.waitHealth(t, name, healthpb.HealthCheckResponse_SERVING)

	proxy.stop()
	i.waitHealth(t, "", healthpb.HealthCheckResponse_NOT_SERVING)
	i.waitHealth(t, name, healthpb.HealthCheckResponse_NOT_SERVING)
	_, listErr := i.catalog.ListProducts(t.Context(), &catalogv1.ListProductsRequest{})
	_, getErr := i.catalog.GetProduct(t.Context(), &catalogv1.GetProductRequest{Id: "mug-white"})
	_, batchErr := i.catalog.BatchGetProducts(t.Context(), &catalogv1.BatchGetProductsRequest{Ids: []string{"mug-white"}})
	for _, err := range []error{listErr, getErr, batchErr} {
		if status.Code(err) != codes.Unavailable {
			t.Errorf("err = %v, 기대 Unavailable", err)
		}
		// 내부 주소나 드라이버 오류가 아닌 정해진 문구만 나가야 한다.
		if msg := status.Convert(err).Message(); msg != "상품 정보를 잠시 사용할 수 없습니다" {
			t.Errorf("노출된 문구 = %q", msg)
		}
	}

	proxy.start(t)
	i.waitHealth(t, "", healthpb.HealthCheckResponse_SERVING)
	r, err := i.catalog.ListProducts(t.Context(), &catalogv1.ListProductsRequest{})
	if err != nil || r.Total != 12 {
		t.Errorf("회복 후 조회: %v, %v", r, err)
	}
	if pw, _ := u.User.Password(); strings.Contains(i.logs.String(), pw) {
		t.Error("로그에 DB 비밀번호가 있음")
	}
}

func TestUnresponsiveDatabase(t *testing.T) {
	u := databaseURL(t)
	proxy := newDBProxy(t, u.Host)
	defer proxy.frozen.Store(false)
	u.Host = proxy.addr
	i := startApp(t, u.String())
	i.waitHealth(t, "", healthpb.HealthCheckResponse_SERVING)

	proxy.frozen.Store(true)
	start := time.Now()
	_, err := i.catalog.ListProducts(t.Context(), &catalogv1.ListProductsRequest{})
	// frontend가 2초를 기다리므로 그 전에 답해야 한다.
	if d := time.Since(start); status.Code(err) != codes.Unavailable || d >= 2*time.Second {
		t.Errorf("err = %v, 걸린 시간 = %v", err, d)
	}
	i.waitHealth(t, "", healthpb.HealthCheckResponse_NOT_SERVING)

	proxy.frozen.Store(false)
	i.waitHealth(t, "", healthpb.HealthCheckResponse_SERVING)
	if _, err := i.catalog.ListProducts(t.Context(), &catalogv1.ListProductsRequest{}); err != nil {
		t.Errorf("회복 후 조회: %v", err)
	}
}

func TestStartsAfterLateDatabase(t *testing.T) {
	u := databaseURL(t)
	proxy := newDBProxy(t, u.Host)
	proxy.stop()
	u.Host = proxy.addr
	i := startApp(t, u.String())
	time.Sleep(2 * time.Second)
	proxy.start(t)
	i.waitHealth(t, "", healthpb.HealthCheckResponse_SERVING)
	if err := i.stop(); err != nil {
		t.Errorf("정상 종료가 아님: %v", err)
	}
}

func TestGivesUpWhenDatabaseNeverComes(t *testing.T) {
	u := databaseURL(t)
	proxy := newDBProxy(t, u.Host)
	proxy.stop()
	u.Host = proxy.addr
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	err = app.Run(t.Context(), app.Config{
		DatabaseURL: u.String(), Listener: l, ConnectTimeout: time.Second,
	}, telemetry.NewLogger(&syncBuffer{}))
	if err == nil || time.Since(start) > 5*time.Second {
		t.Errorf("err = %v, 걸린 시간 = %v", err, time.Since(start))
	}
}

func TestMigrationsAreRepeatable(t *testing.T) {
	snapshot := func() string {
		if err := running(t).stop(); err != nil {
			t.Fatal(err)
		}
		conn, err := pgx.Connect(t.Context(), databaseURL(t).String())
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close(context.Background())
		var s string
		err = conn.QueryRow(t.Context(), `SELECT
			(SELECT json_agg(p ORDER BY id) FROM products p)::text ||
			(SELECT json_agg(m ORDER BY version) FROM schema_migrations m)::text`).Scan(&s)
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	if first, second := snapshot(), snapshot(); first != second {
		t.Errorf("두 번째 실행 후 달라짐:\n%s\n%s", first, second)
	}
}

func TestLogsAreJSON(t *testing.T) {
	i := running(t)
	_, _ = i.catalog.ListProducts(t.Context(), &catalogv1.ListProductsRequest{Query: "비밀검색어"})
	if err := i.stop(); err != nil {
		t.Fatal(err)
	}
	logs := i.logs.String()
	for line := range strings.Lines(logs) {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("JSON이 아님: %q", line)
		}
		for _, k := range []string{"time", "level", "msg", "service"} {
			if _, ok := m[k]; !ok {
				t.Errorf("%s 필드 없음: %s", k, line)
			}
		}
	}
	if !strings.Contains(logs, "/shop.catalog.v1.ProductCatalogService/ListProducts") {
		t.Error("요청 로그가 없음")
	}
	if strings.Contains(logs, "비밀검색어") {
		t.Error("검색어가 로그에 남음")
	}
}
