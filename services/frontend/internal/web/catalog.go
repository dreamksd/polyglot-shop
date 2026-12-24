package web

import (
	"time"

	"go.opentelemetry.io/contrib/instrumentation/google.golang.org/grpc/otelgrpc"
	"google.golang.org/grpc"
	"google.golang.org/grpc/backoff"
	"google.golang.org/grpc/credentials/insecure"

	"polyglot-shop/frontend/internal/telemetry"
)

// DialCatalog은 상품 서비스 연결을 만든다. 실제 접속은 첫 요청 때 한다.
func DialCatalog(addr string, p telemetry.Providers) (*grpc.ClientConn, error) {
	// passthrough: 접속할 때마다 이름을 다시 찾아, 컨테이너가 교체되어 IP가 바뀌어도 바로 따라간다.
	return grpc.NewClient("passthrough:///"+addr,
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithStatsHandler(otelgrpc.NewClientHandler(
			otelgrpc.WithTracerProvider(p.Tracer),
			otelgrpc.WithMeterProvider(p.Meter),
			otelgrpc.WithPropagators(p.Propagator))),
		// 기본값은 재접속 간격이 2분까지 늘어난다. 상품 서비스가 돌아오면 몇 초 안에 회복하게 줄인다.
		grpc.WithConnectParams(grpc.ConnectParams{
			Backoff:           backoff.Config{BaseDelay: 200 * time.Millisecond, Multiplier: 1.6, Jitter: 0.2, MaxDelay: 3 * time.Second},
			MinConnectTimeout: 2 * time.Second,
		}),
	)
}
