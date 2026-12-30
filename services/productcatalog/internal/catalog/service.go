// Package catalog는 상품 조회 gRPC 서비스다.
package catalog

import (
	"context"
	"errors"
	"log/slog"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	catalogv1 "polyglot-shop/productcatalog/internal/genproto/catalogv1"
)

const (
	defaultLimit = 20
	maxLimit     = 100
	maxTextChars = 100
	maxIDs       = 100
	// frontend의 제한 시간 2초보다 먼저 끝나야 원인을 구분할 수 있다.
	dbTimeout = 1500 * time.Millisecond
)

type Service struct {
	catalogv1.UnimplementedProductCatalogServiceServer
	store store
	log   *slog.Logger
}

func NewService(pool *pgxpool.Pool, log *slog.Logger) *Service {
	return &Service{store: store{pool}, log: log}
}

func (s *Service) ListProducts(ctx context.Context, r *catalogv1.ListProductsRequest) (*catalogv1.ListProductsResponse, error) {
	limit := r.GetLimit()
	switch {
	case limit < 0 || limit > maxLimit:
		return nil, status.Error(codes.InvalidArgument, "limit은 0에서 100 사이여야 합니다")
	case r.GetOffset() < 0:
		return nil, status.Error(codes.InvalidArgument, "offset은 0 이상이어야 합니다")
	case tooLong(r.GetQuery()) || tooLong(r.GetCategory()) || tooLong(r.GetBrand()):
		return nil, status.Error(codes.InvalidArgument, "검색어, 카테고리, 브랜드는 100자 이하여야 합니다")
	case hasNUL(r.GetQuery()) || hasNUL(r.GetCategory()) || hasNUL(r.GetBrand()):
		return nil, status.Error(codes.InvalidArgument, "검색어, 카테고리, 브랜드에 쓸 수 없는 문자가 있습니다")
	case r.GetMinPriceKrw() < 0 || r.GetMaxPriceKrw() < 0:
		return nil, status.Error(codes.InvalidArgument, "가격은 0 이상이어야 합니다")
	case orderBy[r.GetSort()] == "":
		return nil, status.Error(codes.InvalidArgument, "정렬 방법이 올바르지 않습니다")
	case len(r.GetPopularIds()) > maxIDs:
		return nil, status.Error(codes.InvalidArgument, "인기 상품 id는 100개까지 보낼 수 있습니다")
	case slices.ContainsFunc(r.GetPopularIds(), hasNUL):
		return nil, status.Error(codes.InvalidArgument, "상품 id가 올바르지 않습니다")
	case limit == 0:
		limit = defaultLimit
	}
	qctx, cancel := context.WithTimeout(ctx, dbTimeout)
	defer cancel()
	res, err := s.store.list(qctx, r, limit)
	if err != nil {
		return nil, s.dbError(ctx, err)
	}
	return res, nil
}

func (s *Service) GetProduct(ctx context.Context, r *catalogv1.GetProductRequest) (*catalogv1.Product, error) {
	if hasNUL(r.GetId()) {
		return nil, status.Error(codes.InvalidArgument, "상품 id가 올바르지 않습니다")
	}
	qctx, cancel := context.WithTimeout(ctx, dbTimeout)
	defer cancel()
	p, err := s.store.get(qctx, r.GetId())
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, status.Error(codes.NotFound, "상품을 찾을 수 없습니다")
	}
	if err != nil {
		return nil, s.dbError(ctx, err)
	}
	return p, nil
}

func (s *Service) BatchGetProducts(ctx context.Context, r *catalogv1.BatchGetProductsRequest) (*catalogv1.BatchGetProductsResponse, error) {
	ids := r.GetIds()
	if len(ids) > maxIDs {
		return nil, status.Error(codes.InvalidArgument, "한 번에 100개까지 조회할 수 있습니다")
	}
	if slices.ContainsFunc(ids, hasNUL) {
		return nil, status.Error(codes.InvalidArgument, "상품 id가 올바르지 않습니다")
	}
	if len(ids) == 0 {
		return &catalogv1.BatchGetProductsResponse{}, nil
	}
	qctx, cancel := context.WithTimeout(ctx, dbTimeout)
	defer cancel()
	products, err := s.store.batch(qctx, ids)
	if err != nil {
		return nil, s.dbError(ctx, err)
	}
	return &catalogv1.BatchGetProductsResponse{Products: products}, nil
}

func tooLong(s string) bool { return utf8.RuneCountInString(s) > maxTextChars }

// PostgreSQL의 text에는 NUL 문자를 넣을 수 없다.
func hasNUL(s string) bool { return strings.ContainsRune(s, 0) }

// dbError는 원인을 로그에만 남기고, 호출자에게는 정해진 문구만 돌려준다.
func (s *Service) dbError(ctx context.Context, err error) error {
	if ctx.Err() != nil { // 호출자가 취소했거나 호출자의 제한 시간이 지났다.
		return status.FromContextError(ctx.Err()).Err()
	}
	s.log.ErrorContext(ctx, "DB 조회 실패", "error", err.Error())
	if isUnavailable(err) {
		return status.Error(codes.Unavailable, "상품 정보를 잠시 사용할 수 없습니다")
	}
	return status.Error(codes.Internal, "상품 정보를 처리하지 못했습니다")
}

func isUnavailable(err error) bool {
	var connectErr *pgconn.ConnectError
	var pgErr *pgconn.PgError
	if errors.As(err, &connectErr) || !errors.As(err, &pgErr) {
		return true // 접속 실패, 끊긴 연결, 시간 초과
	}
	switch pgErr.Code[:min(2, len(pgErr.Code))] {
	case "08", "53", "57": // 연결 오류, 자원 부족, 서버 종료·취소
		return true
	}
	return false
}
