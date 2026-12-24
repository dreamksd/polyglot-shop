package app_test

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"net"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"go.opentelemetry.io/otel/trace"
	colmetricpb "go.opentelemetry.io/proto/otlp/collector/metrics/v1"
	coltracepb "go.opentelemetry.io/proto/otlp/collector/trace/v1"
	commonpb "go.opentelemetry.io/proto/otlp/common/v1"
	tracepb "go.opentelemetry.io/proto/otlp/trace/v1"
	"google.golang.org/grpc"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/metadata"

	catalogv1 "polyglot-shop/productcatalog/internal/genproto/catalogv1"
)

// collector는 받은 내용을 기억하는 가짜 OTLP 수집기다.
type collector struct {
	coltracepb.UnimplementedTraceServiceServer
	mu       sync.Mutex
	spans    []*tracepb.Span
	metrics  map[string]bool
	resource map[string]string
}

func (c *collector) remember(attrs []*commonpb.KeyValue) {
	for _, a := range attrs {
		c.resource[a.Key] = a.Value.GetStringValue()
	}
}

func (c *collector) Export(_ context.Context, r *coltracepb.ExportTraceServiceRequest) (*coltracepb.ExportTraceServiceResponse, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, rs := range r.ResourceSpans {
		c.remember(rs.Resource.Attributes)
		for _, ss := range rs.ScopeSpans {
			c.spans = append(c.spans, ss.Spans...)
		}
	}
	return &coltracepb.ExportTraceServiceResponse{}, nil
}

type metricCollector struct {
	colmetricpb.UnimplementedMetricsServiceServer
	c *collector
}

func (m metricCollector) Export(_ context.Context, r *colmetricpb.ExportMetricsServiceRequest) (*colmetricpb.ExportMetricsServiceResponse, error) {
	m.c.mu.Lock()
	defer m.c.mu.Unlock()
	for _, rm := range r.ResourceMetrics {
		for _, sm := range rm.ScopeMetrics {
			for _, x := range sm.Metrics {
				m.c.metrics[x.Name] = true
			}
		}
	}
	return &colmetricpb.ExportMetricsServiceResponse{}, nil
}

func TestTelemetryExport(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	c := &collector{metrics: map[string]bool{}, resource: map[string]string{}}
	s := grpc.NewServer()
	coltracepb.RegisterTraceServiceServer(s, c)
	colmetricpb.RegisterMetricsServiceServer(s, metricCollector{c: c})
	go s.Serve(l)
	defer s.Stop()
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://"+l.Addr().String())
	t.Setenv("OTEL_SERVICE_NAME", "productcatalog")

	i := running(t)
	const traceID = "0af7651916cd43dd8448eb211c80319c"
	ctx := metadata.AppendToOutgoingContext(t.Context(), "traceparent", "00-"+traceID+"-b7ad6b7169203331-01")
	if _, err := i.catalog.GetProduct(ctx, &catalogv1.GetProductRequest{Id: "mug-white"}); err != nil {
		t.Fatal(err)
	}
	if err := i.stop(); err != nil {
		t.Fatal(err)
	}

	c.mu.Lock()
	defer c.mu.Unlock()
	var rpc, db bool
	for _, sp := range c.spans {
		if strings.Contains(sp.Name, "Health") {
			t.Errorf("헬스체크가 추적됨: %s", sp.Name)
		}
		if hex.EncodeToString(sp.TraceId) != traceID {
			continue
		}
		rpc = rpc || sp.Kind == tracepb.Span_SPAN_KIND_SERVER
		db = db || strings.HasPrefix(sp.Name, "SELECT")
	}
	if !rpc || !db {
		t.Errorf("이어진 trace에 서버 span=%v, DB span=%v", rpc, db)
	}
	if c.resource["service.name"] != "productcatalog" || c.resource["service.version"] != "test-sha" {
		t.Errorf("resource = %v", c.resource)
	}
	for _, want := range []string{"rpc.server.call.duration", "db.client.operation.duration", "pgxpool.acquired_connections"} {
		if !c.metrics[want] {
			t.Errorf("지표 %s 없음", want)
		}
	}
	names := make([]string, 0, len(c.metrics))
	for n := range c.metrics {
		names = append(names, n)
	}
	sort.Strings(names)
	t.Logf("지표: %s", strings.Join(names, " "))

	var logged bool
	for line := range strings.Lines(i.logs.String()) {
		var m map[string]any
		_ = json.Unmarshal([]byte(line), &m)
		if m["trace_id"] == traceID {
			id, err := trace.SpanIDFromHex(m["span_id"].(string))
			logged = err == nil && id.IsValid()
		}
	}
	if !logged {
		t.Errorf("trace_id가 있는 요청 로그가 없음:\n%s", i.logs)
	}
}

func TestWorksWithDeadCollector(t *testing.T) {
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://127.0.0.1:1")
	i := running(t)
	i.waitHealth(t, "", healthpb.HealthCheckResponse_SERVING)
	if _, err := i.catalog.ListProducts(t.Context(), &catalogv1.ListProductsRequest{}); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	if err := i.stop(); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Errorf("종료에 %v 걸림", d)
	}
	for line := range strings.Lines(i.logs.String()) {
		if !json.Valid([]byte(line)) {
			t.Errorf("JSON이 아닌 로그: %q", line)
		}
	}
}
