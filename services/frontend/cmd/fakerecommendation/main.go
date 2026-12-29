// 가짜 추천 서비스 실행 파일. test.sh와 화면 확인에만 쓴다.
package main

import (
	"context"
	"log"
	"net"
	"os/signal"
	"syscall"

	"google.golang.org/grpc"

	"polyglot-shop/frontend/internal/fakecatalog"
	"polyglot-shop/frontend/internal/fakerecommendation"
	recommendationv1 "polyglot-shop/frontend/internal/genproto/recommendationv1"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	l, err := net.Listen("tcp", ":50051")
	if err != nil {
		log.Fatal(err)
	}
	s := grpc.NewServer()
	recommendationv1.RegisterRecommendationServiceServer(s, fakerecommendation.New(fakecatalog.Products()))
	context.AfterFunc(ctx, s.Stop)
	if err := s.Serve(l); err != nil {
		log.Fatal(err)
	}
}
