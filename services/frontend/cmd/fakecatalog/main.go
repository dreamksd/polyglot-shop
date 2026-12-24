// 가짜 상품 서비스 실행 파일. test.sh와 화면 확인에만 쓴다.
package main

import (
	"log"
	"net"
	"os/signal"
	"syscall"

	"context"

	"google.golang.org/grpc"

	"polyglot-shop/frontend/internal/fakecatalog"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	l, err := net.Listen("tcp", ":50051")
	if err != nil {
		log.Fatal(err)
	}
	s := grpc.NewServer()
	catalogv1.RegisterProductCatalogServiceServer(s, fakecatalog.New(fakecatalog.Products()))
	context.AfterFunc(ctx, s.Stop)
	if err := s.Serve(l); err != nil {
		log.Fatal(err)
	}
}
