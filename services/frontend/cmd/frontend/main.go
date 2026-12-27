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

	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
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

	catalogAddr, userAddr := os.Getenv("CATALOG_ADDR"), os.Getenv("USER_ADDR")
	if catalogAddr == "" {
		return errors.New("CATALOG_ADDR is required")
	}
	if userAddr == "" {
		return errors.New("USER_ADDR is required")
	}
	p, err := port()
	if err != nil {
		return err
	}
	providers, err := telemetry.Setup(ctx, version, logger)
	if err != nil {
		return err
	}
	catalog, err := web.Dial(catalogAddr, providers)
	if err != nil {
		return err
	}
	defer catalog.Close()
	user, err := web.Dial(userAddr, providers)
	if err != nil {
		return err
	}
	defer user.Close()
	handler, err := web.New(catalogv1.NewProductCatalogServiceClient(catalog), userv1.NewUserServiceClient(user), logger, providers)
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

	// 처리 중인 요청 5초, 남은 추적 전송 3초. 합쳐서 10초 안에 끝난다.
	drain, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := srv.Shutdown(drain); err != nil {
		logger.Warn("requests cut off during shutdown", "error", err.Error())
		srv.Close()
	}
	flush, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := providers.Shutdown(flush); err != nil {
		logger.Warn("telemetry not fully sent", "error", err.Error())
	}
	logger.Info("frontend stopped")
	return nil
}
