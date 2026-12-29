// frontend 실행 파일. 인자 없이 실행하면 웹 서버, healthcheck를 붙이면 상태 확인이다.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"google.golang.org/grpc"

	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
	recommendationv1 "polyglot-shop/frontend/internal/genproto/recommendationv1"
	userv1 "polyglot-shop/frontend/internal/genproto/userv1"
	"polyglot-shop/frontend/internal/telemetry"
	"polyglot-shop/frontend/internal/web"
)

var version = "dev" // 빌드할 때 GIT_SHA로 바꾼다.

func main() {
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		if err := healthcheck(); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	logger := telemetry.NewLogger(os.Stdout, telemetry.ServiceName())
	if err := run(logger); err != nil {
		logger.Error("frontend stopped", "error", err.Error())
		os.Exit(1)
	}
}

func port() (string, error) {
	p := os.Getenv("PORT")
	if p == "" {
		return "8080", nil
	}
	if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
		return "", errors.New("PORT must be between 1 and 65535")
	}
	return p, nil
}

func healthcheck() error {
	p, err := port()
	if err != nil {
		return err
	}
	c := http.Client{Timeout: 2 * time.Second}
	res, err := c.Get("http://" + net.JoinHostPort("127.0.0.1", p) + "/healthz")
	if err != nil {
		return err
	}
	res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return fmt.Errorf("healthz returned %d", res.StatusCode)
	}
	return nil
}

func run(logger *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	// 하나라도 없으면 어떤 값이 빠졌는지 알리고 시작하지 않는다.
	names := []string{"CATALOG_ADDR", "USER_ADDR", "CART_ADDR", "ORDER_ADDR", "RECOMMENDATION_ADDR"}
	for _, name := range names {
		if os.Getenv(name) == "" {
			return errors.New(name + " is required")
		}
	}
	p, err := port()
	if err != nil {
		return err
	}
	providers, err := telemetry.Setup(ctx, version, logger)
	if err != nil {
		return err
	}
	conns := map[string]*grpc.ClientConn{}
	for _, name := range names {
		conn, err := web.Dial(os.Getenv(name), providers)
		if err != nil {
			return err
		}
		defer conn.Close()
		conns[name] = conn
	}
	handler, err := web.New(web.Services{
		Catalog:        catalogv1.NewProductCatalogServiceClient(conns["CATALOG_ADDR"]),
		User:           userv1.NewUserServiceClient(conns["USER_ADDR"]),
		Cart:           cartv1.NewCartServiceClient(conns["CART_ADDR"]),
		Order:          orderv1.NewOrderServiceClient(conns["ORDER_ADDR"]),
		Recommendation: recommendationv1.NewRecommendationServiceClient(conns["RECOMMENDATION_ADDR"]),
	}, logger, providers)
	if err != nil {
		return err
	}

	srv := &http.Server{
		Addr: ":" + p, Handler: handler,
		ErrorLog:          slog.NewLogLogger(logger.Handler(), slog.LevelWarn),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second,
		WriteTimeout: 15 * time.Second, IdleTimeout: 60 * time.Second,
		MaxHeaderBytes: 64 << 10,
	}
	failed := make(chan error, 1)
	go func() { failed <- srv.ListenAndServe() }()
	logger.Info("frontend started", "port", p, "version", version)

	select {
	case err := <-failed:
		return err
	case <-ctx.Done():
	}
	stop() // 두 번째 신호는 즉시 끝낸다.

	// 처리 중인 요청 7초(가장 긴 주문 생성이 6초), 남은 추적 전송 2초. 합쳐서 10초 안에 끝난다.
	drain, cancel := context.WithTimeout(context.Background(), 7*time.Second)
	defer cancel()
	if err := srv.Shutdown(drain); err != nil {
		logger.Warn("requests cut off during shutdown", "error", err.Error())
		srv.Close()
	}
	flush, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := providers.Shutdown(flush); err != nil {
		logger.Warn("telemetry not fully sent", "error", err.Error())
	}
	logger.Info("frontend stopped")
	return nil
}
