// Package fakecatalog는 테스트와 화면 확인에 쓰는 가짜 상품 서비스다. 운영 이미지에는 넣지 않는다.
package fakecatalog

import (
	"cmp"
	"context"
	"slices"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"

	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
)

type Server struct {
	catalogv1.UnimplementedProductCatalogServiceServer

	mu          sync.Mutex
	products    []*catalogv1.Product
	delay       time.Duration
	err         error
	calls       int
	traceparent string
	last        *catalogv1.ListProductsRequest
}

func New(products []*catalogv1.Product) *Server { return &Server{products: products} }

// SetDelay는 이후 모든 응답을 d만큼 늦춘다.
func (s *Server) SetDelay(d time.Duration) { s.mu.Lock(); s.delay = d; s.mu.Unlock() }

// SetError는 이후 모든 요청을 err로 실패시킨다.
func (s *Server) SetError(err error) { s.mu.Lock(); s.err = err; s.mu.Unlock() }

// SetProducts는 파는 상품을 바꾼다.
func (s *Server) SetProducts(p []*catalogv1.Product) { s.mu.Lock(); s.products = p; s.mu.Unlock() }

func (s *Server) all() []*catalogv1.Product { s.mu.Lock(); defer s.mu.Unlock(); return s.products }

// Calls는 지금까지 받은 요청 수다.
func (s *Server) Calls() int { s.mu.Lock(); defer s.mu.Unlock(); return s.calls }

// LastList는 마지막으로 받은 목록 요청이다.
func (s *Server) LastList() *catalogv1.ListProductsRequest {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.last
}

// Traceparent는 마지막 요청에 실려 온 W3C 추적 헤더다.
func (s *Server) Traceparent() string { s.mu.Lock(); defer s.mu.Unlock(); return s.traceparent }

func (s *Server) enter(ctx context.Context) error {
	s.mu.Lock()
	s.calls++
	if v := metadata.ValueFromIncomingContext(ctx, "traceparent"); len(v) > 0 {
		s.traceparent = v[0]
	}
	delay, err := s.delay, s.err
	s.mu.Unlock()
	select {
	case <-time.After(delay):
		return err
	case <-ctx.Done():
		return status.FromContextError(ctx.Err()).Err()
	}
}

func (s *Server) ListProducts(ctx context.Context, r *catalogv1.ListProductsRequest) (*catalogv1.ListProductsResponse, error) {
	s.mu.Lock()
	s.last = r
	s.mu.Unlock()
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	bad := func(v string) bool { return len([]rune(v)) > 100 || strings.Contains(v, "\x00") }
	if bad(r.Query) || bad(r.Category) || bad(r.Brand) || r.Limit < 0 || r.Limit > 100 || r.Offset < 0 ||
		r.MinPriceKrw < 0 || r.MaxPriceKrw < 0 || len(r.PopularIds) > 100 || slices.ContainsFunc(r.PopularIds, bad) ||
		catalogv1.ProductSort_name[int32(r.Sort)] == "" {
		return nil, status.Error(codes.InvalidArgument, "invalid argument")
	}
	var found []*catalogv1.Product
	categories, brands := map[string]int32{}, map[string]int32{}
	for _, p := range s.all() {
		if !strings.Contains(p.Name, r.Query) && !strings.Contains(p.Description, r.Query) ||
			p.PriceKrw < r.MinPriceKrw || r.MaxPriceKrw > 0 && p.PriceKrw > r.MaxPriceKrw {
			continue
		}
		category := r.Category == "" || p.Category == r.Category
		brand := r.Brand == "" || p.Brand == r.Brand
		if brand {
			categories[p.Category]++
		}
		if category {
			brands[p.Brand]++
		}
		if category && brand {
			found = append(found, p)
		}
	}
	rank := func(p *catalogv1.Product) int {
		if i := slices.Index(r.PopularIds, p.Id); i >= 0 {
			return i
		}
		return len(r.PopularIds)
	}
	slices.SortFunc(found, func(a, b *catalogv1.Product) int {
		order := 0
		switch r.Sort {
		case catalogv1.ProductSort_PRODUCT_SORT_POPULAR:
			order = cmp.Compare(rank(a), rank(b))
		case catalogv1.ProductSort_PRODUCT_SORT_PRICE_ASC:
			order = cmp.Compare(a.PriceKrw, b.PriceKrw)
		case catalogv1.ProductSort_PRODUCT_SORT_PRICE_DESC:
			order = cmp.Compare(b.PriceKrw, a.PriceKrw)
		}
		return cmp.Or(order, cmp.Compare(a.Id, b.Id))
	})
	limit := int(r.Limit)
	if limit == 0 {
		limit = 20
	}
	from := min(int(r.Offset), len(found))
	to := min(from+limit, len(found))
	return &catalogv1.ListProductsResponse{Products: found[from:to], Total: int32(len(found)),
		Categories: facets(categories), Brands: facets(brands)}, nil
}

func facets(counts map[string]int32) []*catalogv1.Facet {
	delete(counts, "")
	var out []*catalogv1.Facet
	for name, n := range counts {
		out = append(out, &catalogv1.Facet{Name: name, Count: n})
	}
	slices.SortFunc(out, func(a, b *catalogv1.Facet) int {
		return cmp.Or(cmp.Compare(b.Count, a.Count), cmp.Compare(a.Name, b.Name))
	})
	return out
}

func (s *Server) GetProduct(ctx context.Context, r *catalogv1.GetProductRequest) (*catalogv1.Product, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	for _, p := range s.all() {
		if p.Id == r.Id {
			return p, nil
		}
	}
	return nil, status.Error(codes.NotFound, "not found")
}

func (s *Server) BatchGetProducts(ctx context.Context, r *catalogv1.BatchGetProductsRequest) (*catalogv1.BatchGetProductsResponse, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	if len(r.Ids) > 100 {
		return nil, status.Error(codes.InvalidArgument, "invalid argument")
	}
	res := &catalogv1.BatchGetProductsResponse{}
	for _, p := range s.all() {
		if slices.Contains(r.Ids, p.Id) {
			res.Products = append(res.Products, p)
		}
	}
	return res, nil
}

// Products는 초기 상품 12개를 id 오름차순으로 돌려준다.
func Products() []*catalogv1.Product {
	p := func(id, name, category, brand string, price int64, desc string) *catalogv1.Product {
		return &catalogv1.Product{Id: id, Name: name, Category: category, Brand: brand, PriceKrw: price,
			Description: desc, ImagePath: "/static/products/" + id + ".svg"}
	}
	return []*catalogv1.Product{
		p("brass-pen", "황동 볼펜", "문구", "사각사각", 24000, "쓸수록 손에 맞게 색이 깊어지는 황동 볼펜입니다. 심은 교체할 수 있습니다."),
		p("canvas-bag", "캔버스 가방", "패션", "올담", 29000, "두꺼운 면 캔버스로 만든 가방입니다. 노트북과 책을 함께 넣을 수 있습니다."),
		p("ceramic-vase", "세라믹 화병", "인테리어", "하루그릇", 28000, "입구가 좁아 꽃 한두 송이만 꽂아도 모양이 잡히는 화병입니다."),
		p("desk-lamp", "데스크 램프", "인테리어", "온도담", 49000, "각도를 조절할 수 있는 책상용 조명입니다."),
		p("glass-tumbler", "유리 텀블러", "주방", "하루그릇", 18000, "차가운 음료와 따뜻한 음료를 모두 담을 수 있는 내열 유리 텀블러입니다."),
		p("knit-scarf", "니트 목도리", "패션", "올담", 39000, "도톰하게 짠 겨울 목도리입니다. 두 번 감아도 목이 답답하지 않습니다."),
		p("linen-apron", "린넨 앞치마", "주방", "올담", 32000, "가볍고 빨리 마르는 린넨 앞치마입니다. 앞쪽에 넓은 주머니가 있습니다."),
		p("mug-white", "화이트 머그컵", "주방", "하루그릇", 12000, "매일 쓰기 좋은 기본 흰색 도자기 컵입니다."),
		p("paper-notebook", "무지 노트", "문구", "사각사각", 6000, "줄이 없는 노트입니다. 펼치면 평평하게 놓입니다."),
		p("soy-candle", "소이 캔들", "인테리어", "온도담", 22000, "콩 왁스로 만든 향초입니다. 은은한 나무 향이 납니다."),
		p("wall-clock", "벽시계", "인테리어", "나무결", 35000, "초침 소리가 나지 않는 벽시계입니다."),
		p("wood-tray", "원목 트레이", "주방", "나무결", 26000, "찻잔과 간식을 한 번에 옮기는 원목 쟁반입니다."),
	}
}
