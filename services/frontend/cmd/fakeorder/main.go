// 가짜 주문 서비스 실행 파일. test.sh와 화면 확인에만 쓴다. CART_ADDR과 CATALOG_ADDR의 서비스를 조회한다.
package main

import (
	"context"
	"log"
	"net"
	"os"
	"os/signal"
	"syscall"

	"google.golang.org/grpc"

	"polyglot-shop/frontend/internal/fakeorder"
	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
	"polyglot-shop/frontend/internal/telemetry"
	"polyglot-shop/frontend/internal/web"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	cart, err := web.Dial(os.Getenv("CART_ADDR"), telemetry.Disabled())
	if err != nil {
		log.Fatal(err)
	}
	catalog, err := web.Dial(os.Getenv("CATALOG_ADDR"), telemetry.Disabled())
	if err != nil {
		log.Fatal(err)
	}
	l, err := net.Listen("tcp", ":50051")
	if err != nil {
		log.Fatal(err)
	}
	s := grpc.NewServer()
	orderv1.RegisterOrderServiceServer(s, fakeorder.New(cartv1.NewCartServiceClient(cart), catalogv1.NewProductCatalogServiceClient(catalog)))
	context.AfterFunc(ctx, s.Stop)
	if err := s.Serve(l); err != nil {
		log.Fatal(err)
	}
}
