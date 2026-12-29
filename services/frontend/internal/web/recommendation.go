package web

import (
	"context"
	"log/slog"
	"sync"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	recommendationv1 "polyglot-shop/frontend/internal/genproto/recommendationv1"
)

const (
	recommendationCount   = 4
	recommendationTimeout = 500 * time.Millisecond
	// 멈춘 추천 서비스가 돌아왔는지 확인하는 간격
	recommendationRetry = 3 * time.Second
)

// recommender는 추천 상품을 조회한다. 추천 서비스가 답하지 않으면 그 뒤의 화면은 기다리지 않게 하고,
// 돌아왔는지는 화면과 별도로 확인한다. 제한 시간만 두면 멈춰 있는 동안 모든 화면이 그만큼 늦어진다.
type recommender struct {
	client recommendationv1.RecommendationServiceClient
	log    *slog.Logger

	mu    sync.Mutex
	down  bool
	retry time.Time // down일 때 다음에 확인할 시각
}

// list는 ids를 뺀 추천 상품이다. 추천할 수 없으면 비어 있고, 화면은 영역을 숨긴다.
func (c *recommender) list(ctx context.Context, ids []string) []*catalogv1.Product {
	c.mu.Lock()
	down := c.down
	check := down && !time.Now().Before(c.retry)
	if check {
		c.retry = time.Now().Add(recommendationRetry)
	}
	c.mu.Unlock()
	if check {
		go c.call(context.WithoutCancel(ctx), ids)
	}
	if down {
		return nil
	}
	return c.call(ctx, ids)
}

func (c *recommender) call(ctx context.Context, ids []string) []*catalogv1.Product {
	call, cancel := context.WithTimeout(ctx, recommendationTimeout)
	defer cancel()
	res, err := c.client.ListRecommendations(call, &recommendationv1.ListRecommendationsRequest{ProductIds: ids, Limit: recommendationCount})
	if err != nil && ctx.Err() != nil {
		return nil // 화면이 더 필요로 하지 않아 취소했다. 추천 서비스의 상태는 알 수 없다.
	}
	code := status.Code(err)
	c.mu.Lock()
	c.down = code == codes.Unavailable || code == codes.DeadlineExceeded
	if c.down {
		c.retry = time.Now().Add(recommendationRetry)
	}
	c.mu.Unlock()
	if err != nil {
		c.log.WarnContext(ctx, "recommendation request failed", "request_id", requestID(ctx), "code", code.String())
		return nil
	}
	return res.GetProducts()
}
