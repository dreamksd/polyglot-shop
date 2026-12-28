// Package fakecart는 테스트와 화면 확인에 쓰는 가짜 장바구니 서비스다. 운영 이미지에는 넣지 않는다.
package fakecart

import (
	"context"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"

	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
)

const (
	maxQuantity = 99
	maxItems    = 50
)

var (
	uuid       = regexp.MustCompile(`^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$`)
	guestToken = regexp.MustCompile(`^[A-Za-z0-9_-]{43}$`)
	errInvalid = status.Error(codes.InvalidArgument, "invalid argument")
)

type Server struct {
	cartv1.UnimplementedCartServiceServer

	mu     sync.Mutex
	carts  map[string][]*cartv1.Item
	orders map[string]bool
	delay  time.Duration
	err    error
	calls  []string
}

func New() *Server { return &Server{carts: map[string][]*cartv1.Item{}, orders: map[string]bool{}} }

// SetDelay는 이후 모든 응답을 d만큼 늦춘다.
func (s *Server) SetDelay(d time.Duration) { s.mu.Lock(); s.delay = d; s.mu.Unlock() }

// SetError는 이후 모든 요청을 err로 실패시킨다.
func (s *Server) SetError(err error) { s.mu.Lock(); s.err = err; s.mu.Unlock() }

// Calls는 지금까지 받은 요청의 이름이다.
func (s *Server) Calls() []string { s.mu.Lock(); defer s.mu.Unlock(); return slices.Clone(s.calls) }

func (s *Server) enter(ctx context.Context, name string) error {
	s.mu.Lock()
	s.calls = append(s.calls, name)
	delay, err := s.delay, s.err
	s.mu.Unlock()
	select {
	case <-time.After(delay):
		return err
	case <-ctx.Done():
		return status.FromContextError(ctx.Err()).Err()
	}
}

func key(o *cartv1.Owner) (string, error) {
	switch {
	case uuid.MatchString(o.GetUserId()):
		return "user:" + o.GetUserId(), nil
	case guestToken.MatchString(o.GetGuestToken()):
		return "guest:" + o.GetGuestToken(), nil
	}
	return "", errInvalid
}

func validID(id string) bool {
	return id != "" && len(id) <= 100 && !strings.ContainsFunc(id, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) })
}

func find(items []*cartv1.Item, id string) int {
	return slices.IndexFunc(items, func(i *cartv1.Item) bool { return i.ProductId == id })
}

// cart는 mu를 잡은 상태에서 부른다. 응답을 보내는 동안 내용이 바뀌지 않게 복사한다.
func (s *Server) cart(key string) *cartv1.Cart {
	return proto.CloneOf(&cartv1.Cart{Items: s.carts[key]})
}

func (s *Server) GetCart(ctx context.Context, r *cartv1.GetCartRequest) (*cartv1.Cart, error) {
	if err := s.enter(ctx, "GetCart"); err != nil {
		return nil, err
	}
	k, err := key(r.Owner)
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.cart(k), nil
}

func (s *Server) AddItem(ctx context.Context, r *cartv1.AddItemRequest) (*cartv1.Cart, error) {
	if err := s.enter(ctx, "AddItem"); err != nil {
		return nil, err
	}
	k, err := key(r.Owner)
	if err != nil {
		return nil, err
	}
	id, n := r.Item.GetProductId(), r.Item.GetQuantity()
	if !validID(id) || n < 1 || n > maxQuantity {
		return nil, errInvalid
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	i := find(s.carts[k], id)
	if (i < 0 && len(s.carts[k]) >= maxItems) || (i >= 0 && s.carts[k][i].Quantity+n > maxQuantity) {
		return nil, status.Error(codes.FailedPrecondition, "cart limit exceeded")
	}
	if i < 0 {
		s.carts[k] = append(s.carts[k], &cartv1.Item{ProductId: id, Quantity: n})
	} else {
		s.carts[k][i].Quantity += n
	}
	return s.cart(k), nil
}

func (s *Server) SetItemQuantity(ctx context.Context, r *cartv1.SetItemQuantityRequest) (*cartv1.Cart, error) {
	if err := s.enter(ctx, "SetItemQuantity"); err != nil {
		return nil, err
	}
	k, err := key(r.Owner)
	if err != nil {
		return nil, err
	}
	if !validID(r.ProductId) || r.Quantity < 0 || r.Quantity > maxQuantity {
		return nil, errInvalid
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	i := find(s.carts[k], r.ProductId)
	switch {
	case i < 0 && r.Quantity > 0:
		return nil, status.Error(codes.NotFound, "not in cart")
	case i >= 0 && r.Quantity == 0:
		s.carts[k] = slices.Delete(s.carts[k], i, i+1)
	case i >= 0:
		s.carts[k][i].Quantity = r.Quantity
	}
	return s.cart(k), nil
}

func (s *Server) MergeCart(ctx context.Context, r *cartv1.MergeCartRequest) (*cartv1.Cart, error) {
	if err := s.enter(ctx, "MergeCart"); err != nil {
		return nil, err
	}
	if !guestToken.MatchString(r.GuestToken) || !uuid.MatchString(r.UserId) {
		return nil, errInvalid
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	from, to := "guest:"+r.GuestToken, "user:"+r.UserId
	for _, item := range s.carts[from] {
		if i := find(s.carts[to], item.ProductId); i >= 0 {
			s.carts[to][i].Quantity = min(maxQuantity, s.carts[to][i].Quantity+item.Quantity)
		} else if len(s.carts[to]) < maxItems {
			s.carts[to] = append(s.carts[to], item)
		}
	}
	delete(s.carts, from)
	return s.cart(to), nil
}

func (s *Server) RemoveOrderedItems(ctx context.Context, r *cartv1.RemoveOrderedItemsRequest) (*cartv1.RemoveOrderedItemsResponse, error) {
	if err := s.enter(ctx, "RemoveOrderedItems"); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.orders[r.OrderId] {
		return &cartv1.RemoveOrderedItemsResponse{}, nil
	}
	s.orders[r.OrderId] = true
	k := "user:" + r.UserId
	for _, item := range r.Items {
		if i := find(s.carts[k], item.ProductId); i >= 0 {
			if s.carts[k][i].Quantity -= item.Quantity; s.carts[k][i].Quantity <= 0 {
				s.carts[k] = slices.Delete(s.carts[k], i, i+1)
			}
		}
	}
	return &cartv1.RemoveOrderedItemsResponse{}, nil
}
