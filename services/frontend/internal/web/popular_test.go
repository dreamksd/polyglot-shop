package web

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"testing"
	"testing/synctest"
	"time"

	"google.golang.org/grpc"

	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
)

type stubOrder struct {
	orderv1.OrderServiceClient
	calls int
	hung  bool
	ids   []string
}

func (s *stubOrder) ListBestSellers(ctx context.Context, _ *orderv1.ListBestSellersRequest, _ ...grpc.CallOption) (*orderv1.ListBestSellersResponse, error) {
	s.calls++
	if s.hung {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	if ctx.Err() != nil {
		return nil, errors.New("canceled")
	}
	return &orderv1.ListBestSellersResponse{ProductIds: s.ids}, nil
}

func TestBestSellersMemory(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		order := &stubOrder{ids: []string{"a"}}
		c := &bestSellers{client: order, log: slog.New(slog.DiscardHandler)}
		check := func(step string, ids, calls int, took time.Duration) {
			t.Helper()
			ctx, cancel := context.WithCancel(t.Context())
			cancel() // 요청자가 끊어도 결과는 다음 요청이 쓴다.
			began := time.Now()
			if got := c.list(ctx); len(got) != ids || order.calls != calls || time.Since(began) != took {
				t.Errorf("%s: ids=%v calls=%d 걸린 시간=%s", step, got, order.calls, time.Since(began))
			}
		}
		check("처음", 1, 1, 0)
		time.Sleep(59 * time.Second)
		check("60초 전", 1, 1, 0)
		time.Sleep(time.Second)
		order.hung = true
		check("60초 뒤 실패", 0, 2, 300*time.Millisecond)
		order.hung = false
		time.Sleep(9 * time.Second)
		check("실패하고 10초 전", 0, 2, 0)
		time.Sleep(time.Second)
		check("회복", 1, 3, 0)
	})
}

// catalog는 100개를 넘거나 NUL이 든 popular_ids를 거절한다.
func TestBestSellersFitCatalog(t *testing.T) {
	ids := []string{"\x00", ""}
	for i := range 120 {
		ids = append(ids, fmt.Sprintf("p-%03d", i))
	}
	c := &bestSellers{client: &stubOrder{ids: ids}, log: slog.New(slog.DiscardHandler)}
	if got := c.list(t.Context()); len(got) != 100 || got[0] != "p-000" {
		t.Errorf("인기 순서 = %q", got)
	}
}
