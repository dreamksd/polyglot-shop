// Package app은 서비스의 시작, 상태 확인, 종료를 조립한다.
package app

import (
	"context"
	"log/slog"
	"net"
	"runtime/debug"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"go.opentelemetry.io/contrib/instrumentation/google.golang.org/grpc/otelgrpc"
	"go.opentelemetry.io/contrib/instrumentation/google.golang.org/grpc/otelgrpc/filters"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/health"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/status"

	"polyglot-shop/productcatalog/internal/catalog"
	"polyglot-shop/productcatalog/internal/database"
	catalogv1 "polyglot-shop/productcatalog/internal/genproto/catalogv1"
	"polyglot-shop/productcatalog/internal/telemetry"
)

const (
	probeInterval = time.Second
	probeTimeout  = time.Second
	// 두 값의 합이 종료 제한 10초보다 작아야 한다.
	drainTimeout     = 5 * time.Second
	telemetryTimeout = 3 * time.Second
)

type Config struct {
	DatabaseURL    string
	Listener       net.Listener // Run이 닫는다.
	Version        string
	ConnectTimeout time.Duration // 시작할 때 DB를 기다리는 최대 시간
}

// Run은 ctx가 취소될 때까지 서비스를 실행하고 정상 종료한다.
func Run(ctx context.Context, cfg Config, log *slog.Logger) error {
	defer cfg.Listener.Close()
	dbCfg, err := database.ParseConfig(cfg.DatabaseURL)
	if err != nil {
		return err
	}
	shutdownTelemetry, err := telemetry.Setup(ctx, cfg.Version, log)
	if err != nil {
		return err
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), telemetryTimeout)
		defer cancel()
		if err := shutdownTelemetry(ctx); err != nil {
			log.Warn("남은 추적·지표를 보내지 못함", "error", err.Error())
		}
	}()

	if err := database.Migrate(ctx, dbCfg, cfg.ConnectTimeout, log); err != nil {
		if ctx.Err() != nil {
			return nil // 기다리는 중에 종료 요청을 받았다.
		}
		return err
	}
	// 풀은 종료 요청 뒤에도 처리 중인 요청이 끝날 때까지 살아 있어야 한다.
	pool, err := database.NewPool(context.WithoutCancel(ctx), dbCfg)
	if err != nil {
		return err
	}
	defer pool.Close()
	probe, err := database.NewProbePool(context.WithoutCancel(ctx), dbCfg)
	if err != nil {
		return err
	}
	defer probe.Close()

	server := grpc.NewServer(
		grpc.StatsHandler(otelgrpc.NewServerHandler(otelgrpc.WithFilter(filters.Not(filters.HealthCheck())))),
		grpc.UnaryInterceptor(logRequests(log)),
	)
	catalogv1.RegisterProductCatalogServiceServer(server, catalog.NewService(pool, log))
	healthServer := health.NewServer()
	healthpb.RegisterHealthServer(server, healthServer)

	probeCtx, stopProbe := context.WithCancel(ctx)
	probeDone := make(chan struct{})
	go func() {
		defer close(probeDone)
		watchDatabase(probeCtx, probe, healthServer, log)
	}()
	defer func() { stopProbe(); <-probeDone }()

	served := make(chan error, 1)
	go func() { served <- server.Serve(cfg.Listener) }()
	log.Info("서비스 시작", "address", cfg.Listener.Addr().String(), "version", cfg.Version)

	select {
	case err := <-served:
		return err
	case <-ctx.Done():
	}
	log.Info("종료 시작")
	healthServer.Shutdown()
	force := time.AfterFunc(drainTimeout, server.Stop)
	defer force.Stop()
	server.GracefulStop()
	log.Info("종료 완료")
	return nil
}

// watchDatabase는 DB에 닿는지 주기적으로 확인해 health 상태에 반영한다.
func watchDatabase(ctx context.Context, probe *pgxpool.Pool, h *health.Server, log *slog.Logger) {
	set := func(s healthpb.HealthCheckResponse_ServingStatus) {
		h.SetServingStatus("", s)
		h.SetServingStatus(catalogv1.ProductCatalogService_ServiceDesc.ServiceName, s)
	}
	set(healthpb.HealthCheckResponse_NOT_SERVING)
	ticker := time.NewTicker(probeInterval)
	defer ticker.Stop()
	serving := false
	for {
		pingCtx, cancel := context.WithTimeout(ctx, probeTimeout)
		err := probe.Ping(pingCtx)
		cancel()
		if ctx.Err() != nil {
			return
		}
		switch {
		case err == nil && !serving:
			serving = true
			set(healthpb.HealthCheckResponse_SERVING)
			log.Info("DB 연결됨")
		case err != nil && serving:
			serving = false
			set(healthpb.HealthCheckResponse_NOT_SERVING)
			log.Error("DB 연결 끊김", "error", err.Error())
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// logRequests는 요청마다 결과를 남기고, 한 요청의 panic이 서비스 전체를 멈추지 않게 한다.
// 검색어 같은 요청 내용은 남기지 않는다.
func logRequests(log *slog.Logger) grpc.UnaryServerInterceptor {
	return func(ctx context.Context, req any, info *grpc.UnaryServerInfo, next grpc.UnaryHandler) (resp any, err error) {
		if info.FullMethod == healthpb.Health_Check_FullMethodName {
			return next(ctx, req)
		}
		start := time.Now()
		defer func() {
			if p := recover(); p != nil {
				log.ErrorContext(ctx, "요청 처리 중 panic", "panic", p, "stack", string(debug.Stack()))
				resp, err = nil, status.Error(codes.Internal, "상품 정보를 처리하지 못했습니다")
			}
			code := status.Code(err)
			level := slog.LevelInfo
			if code == codes.Internal || code == codes.Unavailable || code == codes.Unknown {
				level = slog.LevelError
			}
			log.Log(ctx, level, "요청 처리", "method", info.FullMethod, "code", code.String(),
				"duration_ms", float64(time.Since(start).Microseconds())/1000)
		}()
		return next(ctx, req)
	}
}
