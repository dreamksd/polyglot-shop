package telemetry

import (
	"context"
	"log/slog"
	"net"
	"strings"
	"testing"
	"time"

	collectormetrics "go.opentelemetry.io/proto/otlp/collector/metrics/v1"
	collectortrace "go.opentelemetry.io/proto/otlp/collector/trace/v1"
	"google.golang.org/grpc"
)

type traceSink struct {
	collectortrace.UnimplementedTraceServiceServer
	got chan string
}

func (s traceSink) Export(_ context.Context, r *collectortrace.ExportTraceServiceRequest) (*collectortrace.ExportTraceServiceResponse, error) {
	s.got <- r.String()
	return &collectortrace.ExportTraceServiceResponse{}, nil
}

type metricSink struct {
	collectormetrics.UnimplementedMetricsServiceServer
	got chan string
}

func (s metricSink) Export(_ context.Context, r *collectormetrics.ExportMetricsServiceRequest) (*collectormetrics.ExportMetricsServiceResponse, error) {
	s.got <- r.String()
	return &collectormetrics.ExportMetricsServiceResponse{}, nil
}

func TestSetupExports(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	got := make(chan string, 10)
	s := grpc.NewServer()
	collectortrace.RegisterTraceServiceServer(s, traceSink{got: got})
	collectormetrics.RegisterMetricsServiceServer(s, metricSink{got: got})
	go s.Serve(l)
	defer s.Stop()

	t.Setenv("OTEL_SERVICE_NAME", "frontend")
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://"+l.Addr().String())
	p, err := Setup(t.Context(), "abc123", slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatal(err)
	}
	_, span := p.Tracer.Tracer("t").Start(t.Context(), "test-span")
	span.End()
	c, _ := p.Meter.Meter("t").Int64Counter("test.counter")
	c.Add(t.Context(), 1)
	if err := p.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}
	close(got)
	all := ""
	for g := range got {
		if !strings.Contains(g, "abc123") || !strings.Contains(g, "frontend") {
			t.Errorf("서비스 이름이나 버전이 없다: %s", g)
		}
		all += g
	}
	if !strings.Contains(all, "test-span") || !strings.Contains(all, "test.counter") {
		t.Errorf("추적이나 지표가 도착하지 않았다: %s", all)
	}
}

func TestSetupWithoutEndpointIsOff(t *testing.T) {
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "")
	p, err := Setup(t.Context(), "x", slog.New(slog.DiscardHandler))
	if err != nil {
		t.Fatal(err)
	}
	_, span := p.Tracer.Tracer("t").Start(t.Context(), "s")
	if span.SpanContext().IsValid() {
		t.Error("주소가 없는데 추적이 켜졌다")
	}
}

func TestSetupDoesNotWaitForCollector(t *testing.T) {
	t.Setenv("OTEL_EXPORTER_OTLP_ENDPOINT", "http://127.0.0.1:1")
	began := time.Now()
	if _, err := Setup(t.Context(), "x", slog.New(slog.DiscardHandler)); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(began); d > time.Second {
		t.Errorf("시작이 %s 늦어졌다", d)
	}
}
