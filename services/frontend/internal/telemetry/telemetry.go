// Package telemetry는 추적, 지표, JSON 로그를 준비한다.
package telemetry

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"os"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetricgrpc"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc"
	"go.opentelemetry.io/otel/metric"
	metricnoop "go.opentelemetry.io/otel/metric/noop"
	"go.opentelemetry.io/otel/propagation"
	sdkmetric "go.opentelemetry.io/otel/sdk/metric"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	"go.opentelemetry.io/otel/trace"
	tracenoop "go.opentelemetry.io/otel/trace/noop"
)

type Providers struct {
	Tracer     trace.TracerProvider
	Meter      metric.MeterProvider
	Propagator propagation.TextMapPropagator
	shutdown   []func(context.Context) error
}

// Shutdown은 남은 추적과 지표를 보내고 끝낸다.
func (p Providers) Shutdown(ctx context.Context) error {
	var errs []error
	for _, f := range p.shutdown {
		errs = append(errs, f(ctx))
	}
	return errors.Join(errs...)
}

// Disabled는 아무것도 기록하지 않는다. 외부에서 온 추적 헤더도 읽지 않는다.
func Disabled() Providers {
	return Providers{
		Tracer:     tracenoop.NewTracerProvider(),
		Meter:      metricnoop.NewMeterProvider(),
		Propagator: propagation.NewCompositeTextMapPropagator(),
	}
}

// ServiceName은 로그와 추적에 쓰는 서비스 이름이다.
func ServiceName() string {
	if n := os.Getenv("OTEL_SERVICE_NAME"); n != "" {
		return n
	}
	return "frontend"
}

// Setup은 OTEL_EXPORTER_OTLP_ENDPOINT가 있으면 수집을 켠다. 수집기 연결을 기다리지 않는다.
func Setup(ctx context.Context, version string, logger *slog.Logger) (Providers, error) {
	if os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT") == "" {
		return Disabled(), nil
	}
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) {
		logger.Warn("telemetry error", "error", err.Error())
	}))
	res, err := resource.New(ctx, resource.WithTelemetrySDK(), resource.WithFromEnv(), resource.WithAttributes(
		attribute.String("service.name", ServiceName()),
		attribute.String("service.version", version),
	))
	if err != nil {
		return Providers{}, err
	}
	traces, err := otlptracegrpc.New(ctx)
	if err != nil {
		return Providers{}, err
	}
	metrics, err := otlpmetricgrpc.New(ctx)
	if err != nil {
		return Providers{}, err
	}
	tp := sdktrace.NewTracerProvider(sdktrace.WithBatcher(traces), sdktrace.WithResource(res))
	mp := sdkmetric.NewMeterProvider(
		sdkmetric.WithReader(sdkmetric.NewPeriodicReader(metrics)), sdkmetric.WithResource(res), MetricViews())
	return Providers{
		Tracer: tp, Meter: mp, Propagator: propagation.TraceContext{},
		shutdown: []func(context.Context) error{tp.Shutdown, mp.Shutdown},
	}, nil
}

// MetricViews는 요청자가 마음대로 바꿀 수 있는 Host 헤더 값을 지표에서 뺀다.
// 그대로 두면 값의 종류가 무한히 늘 수 있다.
func MetricViews() sdkmetric.Option {
	return sdkmetric.WithView(sdkmetric.NewView(
		sdkmetric.Instrument{Name: "http.server.*"},
		sdkmetric.Stream{AttributeFilter: attribute.NewDenyKeysFilter("server.address", "server.port")},
	))
}

// NewLogger는 한 줄 JSON 로그를 쓰고, 요청 처리 중이면 trace_id와 span_id를 붙인다.
func NewLogger(w io.Writer, service string) *slog.Logger {
	return slog.New(traceHandler{slog.NewJSONHandler(w, nil)}).With("service", service)
}

type traceHandler struct{ slog.Handler }

func (h traceHandler) Handle(ctx context.Context, r slog.Record) error {
	if sc := trace.SpanContextFromContext(ctx); sc.IsValid() {
		r.AddAttrs(slog.String("trace_id", sc.TraceID().String()), slog.String("span_id", sc.SpanID().String()))
	}
	return h.Handler.Handle(ctx, r)
}

func (h traceHandler) WithAttrs(a []slog.Attr) slog.Handler {
	return traceHandler{h.Handler.WithAttrs(a)}
}
func (h traceHandler) WithGroup(n string) slog.Handler { return traceHandler{h.Handler.WithGroup(n)} }
