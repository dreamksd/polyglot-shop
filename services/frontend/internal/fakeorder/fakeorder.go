// Package fakeorder는 테스트와 화면 확인에 쓰는 가짜 주문 서비스다. 운영 이미지에는 넣지 않는다.
// 실제 서비스처럼 cart와 catalog를 조회해 주문을 만든다.
package fakeorder

import (
	"cmp"
	"context"
	"crypto/rand"
	"fmt"
	"maps"
	"slices"
	"sync"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
)

type order struct {
	*orderv1.Order
	user, key string
}

type Server struct {
	orderv1.UnimplementedOrderServiceServer
	cart    cartv1.CartServiceClient
	catalog catalogv1.ProductCatalogServiceClient

	creating sync.Mutex // 주문은 하나씩 만든다.

	mu     sync.Mutex
	orders []order // 오래된 순
	delay  time.Duration
	err    error
	calls  int
	last   *orderv1.CreateOrderRequest
	best   []*orderv1.ListBestSellersRequest
}

func New(cart cartv1.CartServiceClient, catalog catalogv1.ProductCatalogServiceClient) *Server {
	return &Server{cart: cart, catalog: catalog}
}

// SetDelay는 이후 모든 응답을 d만큼 늦춘다.
func (s *Server) SetDelay(d time.Duration) { s.mu.Lock(); s.delay = d; s.mu.Unlock() }

// SetError는 이후 모든 요청을 err로 실패시킨다.
func (s *Server) SetError(err error) { s.mu.Lock(); s.err = err; s.mu.Unlock() }

// Calls는 지금까지 받은 요청 수다. 많이 팔린 상품 조회는 따로 센다.
func (s *Server) Calls() int { s.mu.Lock(); defer s.mu.Unlock(); return s.calls }

// Last는 마지막으로 받은 주문 생성 요청이다.
func (s *Server) Last() *orderv1.CreateOrderRequest { s.mu.Lock(); defer s.mu.Unlock(); return s.last }

// Count는 저장한 주문 수다.
func (s *Server) Count() int { s.mu.Lock(); defer s.mu.Unlock(); return len(s.orders) }

// BestSellerRequests는 지금까지 받은 많이 팔린 상품 조회다.
func (s *Server) BestSellerRequests() []*orderv1.ListBestSellersRequest {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.best)
}

func (s *Server) enter(ctx context.Context) error {
	s.mu.Lock()
	s.calls++
	s.mu.Unlock()
	return s.wait(ctx)
}

func (s *Server) wait(ctx context.Context) error {
	s.mu.Lock()
	delay, err := s.delay, s.err
	s.mu.Unlock()
	select {
	case <-time.After(delay):
		return err
	case <-ctx.Done():
		return status.FromContextError(ctx.Err()).Err()
	}
}

func (s *Server) find(match func(order) bool) *orderv1.Order {
	s.mu.Lock()
	defer s.mu.Unlock()
	if i := slices.IndexFunc(s.orders, match); i >= 0 {
		return s.orders[i].Order
	}
	return nil
}

func (s *Server) CreateOrder(ctx context.Context, r *orderv1.CreateOrderRequest) (*orderv1.Order, error) {
	s.mu.Lock()
	s.last = r
	s.mu.Unlock()
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	s.creating.Lock()
	defer s.creating.Unlock()
	if o := s.find(func(o order) bool { return o.user == r.UserId && o.key == r.IdempotencyKey }); o != nil {
		return o, nil
	}
	cart, err := s.cart.GetCart(ctx, &cartv1.GetCartRequest{Owner: &cartv1.Owner{Owner: &cartv1.Owner_UserId{UserId: r.UserId}}})
	if err != nil {
		return nil, status.Error(codes.Unavailable, "unavailable")
	}
	var ids []string
	for _, i := range cart.Items {
		ids = append(ids, i.ProductId)
	}
	found, err := s.catalog.BatchGetProducts(ctx, &catalogv1.BatchGetProductsRequest{Ids: ids})
	if err != nil {
		return nil, status.Error(codes.Unavailable, "unavailable")
	}
	if len(ids) == 0 || len(found.Products) != len(ids) {
		return nil, status.Error(codes.FailedPrecondition, "cart cannot be ordered")
	}
	id := make([]byte, 16)
	rand.Read(id)
	o := &orderv1.Order{Id: fmt.Sprintf("%x-%x-%x-%x-%x", id[:4], id[4:6], id[6:8], id[8:10], id[10:]),
		Status: orderv1.OrderStatus_ORDER_STATUS_PLACED, CreatedAtUnix: time.Now().Unix()}
	for _, i := range cart.Items {
		p := found.Products[slices.IndexFunc(found.Products, func(p *catalogv1.Product) bool { return p.Id == i.ProductId })]
		o.Items = append(o.Items, &orderv1.OrderItem{ProductId: p.Id, Name: p.Name, UnitPriceKrw: p.PriceKrw, Quantity: i.Quantity})
		o.TotalKrw += p.PriceKrw * int64(i.Quantity)
	}
	if o.TotalKrw != r.ExpectedTotalKrw {
		return nil, status.Error(codes.Aborted, "total changed")
	}
	s.mu.Lock()
	s.orders = append(s.orders, order{o, r.UserId, r.IdempotencyKey})
	s.mu.Unlock()
	s.cart.RemoveOrderedItems(ctx, &cartv1.RemoveOrderedItemsRequest{UserId: r.UserId, OrderId: o.Id, Items: cart.Items})
	return o, nil
}

func (s *Server) GetOrder(ctx context.Context, r *orderv1.GetOrderRequest) (*orderv1.Order, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	if o := s.find(func(o order) bool { return o.user == r.UserId && o.Id == r.OrderId }); o != nil {
		return o, nil
	}
	return nil, status.Error(codes.NotFound, "not found")
}

func (s *Server) ListOrders(ctx context.Context, r *orderv1.ListOrdersRequest) (*orderv1.ListOrdersResponse, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	if r.Limit < 0 || r.Limit > 100 || r.Offset < 0 {
		return nil, status.Error(codes.InvalidArgument, "invalid argument")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	var mine []*orderv1.Order
	for _, o := range slices.Backward(s.orders) {
		if o.user == r.UserId {
			mine = append(mine, o.Order)
		}
	}
	limit := int(r.Limit)
	if limit == 0 {
		limit = 20
	}
	from := min(int(r.Offset), len(mine))
	to := min(from+limit, len(mine))
	return &orderv1.ListOrdersResponse{Orders: mine[from:to], Total: int32(len(mine))}, nil
}

func (s *Server) ListBestSellers(ctx context.Context, r *orderv1.ListBestSellersRequest) (*orderv1.ListBestSellersResponse, error) {
	s.mu.Lock()
	s.best = append(s.best, r)
	s.mu.Unlock()
	if err := s.wait(ctx); err != nil {
		return nil, err
	}
	if r.Limit < 0 || r.Limit > 100 {
		return nil, status.Error(codes.InvalidArgument, "invalid argument")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	since := time.Now().AddDate(0, 0, -30).Unix()
	sold := map[string]int32{}
	for _, o := range s.orders {
		if o.CreatedAtUnix < since {
			continue
		}
		for _, i := range o.Items {
			sold[i.ProductId] += i.Quantity
		}
	}
	ids := slices.SortedFunc(maps.Keys(sold), func(a, b string) int {
		return cmp.Or(cmp.Compare(sold[b], sold[a]), cmp.Compare(a, b))
	})
	limit := int(r.Limit)
	if limit == 0 {
		limit = 20
	}
	return &orderv1.ListBestSellersResponse{ProductIds: ids[:min(limit, len(ids))]}, nil
}
