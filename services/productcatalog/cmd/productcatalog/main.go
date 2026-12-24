// productcatalog은 상품 조회 gRPC 서비스다.
// `productcatalog healthcheck`는 실행 중인 서비스의 상태를 확인해 종료 코드로 알린다.
package main

import (
	"cmp"
	"context"
	"fmt"
	"net"
	"os"
	"os/signal"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"

	"polyglot-shop/productcatalog/internal/app"
	"polyglot-shop/productcatalog/internal/telemetry"
)

var version = "dev" // 빌드할 때 GIT_SHA로 바뀐다.

func main() {
	port := cmp.Or(os.Getenv("PORT"), "50051")
	if len(os.Args) == 2 && os.Args[1] == "healthcheck" {
		if err := healthcheck(net.JoinHostPort("127.0.0.1", port)); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}

	log := telemetry.NewLogger(os.Stdout)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	listener, err := net.Listen("tcp", ":"+port)
	if err == nil {
		err = app.Run(ctx, app.Config{
			DatabaseURL:    os.Getenv("DATABASE_URL"),
			Listener:       listener,
			Version:        version,
			ConnectTimeout: 30 * time.Second,
		}, log)
	}
	if err != nil {
		log.Error("서비스 종료", "error", err.Error())
		os.Exit(1)
	}
}

func healthcheck(addr string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	conn, err := grpc.NewClient(addr, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return err
	}
	defer conn.Close()
	r, err := healthpb.NewHealthClient(conn).Check(ctx, &healthpb.HealthCheckRequest{})
	if err != nil {
		return err
	}
	if r.Status != healthpb.HealthCheckResponse_SERVING {
		return fmt.Errorf("상태: %s", r.Status)
	}
	return nil
}
