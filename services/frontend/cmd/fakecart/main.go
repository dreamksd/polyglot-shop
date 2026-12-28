// 가짜 장바구니 서비스 실행 파일. test.sh와 화면 확인에만 쓴다.
package main

import (
	"context"
	"log"
	"net"
	"os/signal"
	"syscall"

	"google.golang.org/grpc"

	"polyglot-shop/frontend/internal/fakecart"
	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	l, err := net.Listen("tcp", ":50051")
	if err != nil {
		log.Fatal(err)
	}
	s := grpc.NewServer()
	cartv1.RegisterCartServiceServer(s, fakecart.New())
	context.AfterFunc(ctx, s.Stop)
	if err := s.Serve(l); err != nil {
		log.Fatal(err)
	}
}
