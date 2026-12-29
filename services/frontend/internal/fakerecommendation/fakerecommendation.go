// Package fakerecommendation은 테스트와 화면 확인에 쓰는 가짜 추천 서비스다. 운영 이미지에는 넣지 않는다.
package fakerecommendation

import (
	"context"
	"slices"
	"sync"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	recommendationv1 "polyglot-shop/frontend/internal/genproto/recommendationv1"
)

type Server struct {
	recommendationv1.UnimplementedRecommendationServiceServer

	mu       sync.Mutex
	products []*catalogv1.Product
	delay    time.Duration
	err      error
	requests []*recommendationv1.ListRecommendationsRequest
}

func New(products []*catalogv1.Product) *Server { return &Server{products: products} }

// SetDelay는 이후 모든 응답을 d만큼 늦춘다.
func (s *Server) SetDelay(d time.Duration) { s.mu.Lock(); s.delay = d; s.mu.Unlock() }

// SetError는 이후 모든 요청을 err로 실패시킨다.
func (s *Server) SetError(err error) { s.mu.Lock(); s.err = err; s.mu.Unlock() }

// SetProducts는 추천할 상품을 바꾼다.
func (s *Server) SetProducts(p []*catalogv1.Product) { s.mu.Lock(); s.products = p; s.mu.Unlock() }

// Requests는 지금까지 받은 요청이다.
func (s *Server) Requests() []*recommendationv1.ListRecommendationsRequest {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.requests)
}

func (s *Server) ListRecommendations(ctx context.Context, r *recommendationv1.ListRecommendationsRequest) (*recommendationv1.ListRecommendationsResponse, error) {
	s.mu.Lock()
	s.requests = append(s.requests, r)
	products, delay, err := s.products, s.delay, s.err
	s.mu.Unlock()
	select {
	case <-time.After(delay):
	case <-ctx.Done():
		return nil, status.FromContextError(ctx.Err()).Err()
	}
	if err != nil {
		return nil, err
	}
	if len(r.ProductIds) > 100 || r.Limit < 0 || r.Limit > 12 ||
		slices.ContainsFunc(r.ProductIds, func(id string) bool { return id == "" || len(id) > 100 }) {
		return nil, status.Error(codes.InvalidArgument, "invalid argument")
	}
	limit := int(r.Limit)
	if limit == 0 {
		limit = 4
	}
	categories := map[string]bool{}
	for _, p := range products {
		if slices.Contains(r.ProductIds, p.Id) {
			categories[p.Category] = true
		}
	}
	var same, others []*catalogv1.Product
	for _, p := range products {
		switch {
		case slices.Contains(r.ProductIds, p.Id):
		case categories[p.Category]:
			same = append(same, p)
		default:
			others = append(others, p)
		}
	}
	found := append(same, others...)
	return &recommendationv1.ListRecommendationsResponse{Products: found[:min(limit, len(found))]}, nil
}
