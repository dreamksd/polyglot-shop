package catalog

import (
	"context"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	catalogv1 "polyglot-shop/productcatalog/internal/genproto/catalogv1"
)

const (
	columns = "id, name, description, price_krw, image_path, category, brand"
	// LIKE 대신 strpos를 써서 %와 _도 글자 그대로 찾는다.
	matches = `(@query = '' OR strpos(lower(name), lower(@query)) > 0 OR strpos(lower(description), lower(@query)) > 0)
		AND (@min::bigint = 0 OR price_krw >= @min) AND (@max::bigint = 0 OR price_krw <= @max)`
	inCategory = " AND (@category = '' OR category = @category)"
	inBrand    = " AND (@brand = '' OR brand = @brand)"
)

// 정렬 SQL은 여기 있는 문구만 쓴다.
var orderBy = map[catalogv1.ProductSort]string{
	catalogv1.ProductSort_PRODUCT_SORT_UNSPECIFIED: "id",
	catalogv1.ProductSort_PRODUCT_SORT_POPULAR:     "array_position(@popular::text[], id) NULLS LAST, id",
	catalogv1.ProductSort_PRODUCT_SORT_PRICE_ASC:   "price_krw, id",
	catalogv1.ProductSort_PRODUCT_SORT_PRICE_DESC:  "price_krw DESC, id",
}

type store struct{ pool *pgxpool.Pool }

func (s store) list(ctx context.Context, r *catalogv1.ListProductsRequest, limit int32) (*catalogv1.ListProductsResponse, error) {
	args := pgx.NamedArgs{
		"query": r.GetQuery(), "category": r.GetCategory(), "brand": r.GetBrand(),
		"min": r.GetMinPriceKrw(), "max": r.GetMaxPriceKrw(),
		"popular": r.GetPopularIds(), "limit": limit, "offset": r.GetOffset(),
	}
	res := &catalogv1.ListProductsResponse{}
	err := s.pool.QueryRow(ctx, "SELECT count(*) FROM products WHERE "+matches+inCategory+inBrand, args).Scan(&res.Total)
	if err != nil {
		return nil, err
	}
	rows, err := s.pool.Query(ctx, "SELECT "+columns+" FROM products WHERE "+matches+inCategory+inBrand+
		" ORDER BY "+orderBy[r.GetSort()]+" LIMIT @limit OFFSET @offset", args)
	if err != nil {
		return nil, err
	}
	if res.Products, err = pgx.CollectRows(rows, scan); err != nil {
		return nil, err
	}
	// 자기 자신의 조건은 빼고 세야 다른 값으로 바꿔 고를 수 있다.
	if res.Categories, err = s.facets(ctx, "category", inBrand, args); err != nil {
		return nil, err
	}
	res.Brands, err = s.facets(ctx, "brand", inCategory, args)
	return res, err
}

// facets의 column과 condition에는 이 파일에 적힌 문구만 넘긴다.
func (s store) facets(ctx context.Context, column, condition string, args pgx.NamedArgs) ([]*catalogv1.Facet, error) {
	rows, err := s.pool.Query(ctx, "SELECT "+column+", count(*) FROM products WHERE "+matches+condition+
		" AND "+column+" <> '' GROUP BY "+column+" ORDER BY count(*) DESC, "+column+` COLLATE "C"`, args)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (*catalogv1.Facet, error) {
		f := &catalogv1.Facet{}
		err := row.Scan(&f.Name, &f.Count)
		return f, err
	})
}

func (s store) get(ctx context.Context, id string) (*catalogv1.Product, error) {
	rows, err := s.pool.Query(ctx, "SELECT "+columns+" FROM products WHERE id = $1", id)
	if err != nil {
		return nil, err
	}
	return pgx.CollectExactlyOneRow(rows, scan)
}

func (s store) batch(ctx context.Context, ids []string) ([]*catalogv1.Product, error) {
	rows, err := s.pool.Query(ctx, "SELECT "+columns+" FROM products WHERE id = ANY($1) ORDER BY id", ids)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, scan)
}

func scan(row pgx.CollectableRow) (*catalogv1.Product, error) {
	p := &catalogv1.Product{}
	err := row.Scan(&p.Id, &p.Name, &p.Description, &p.PriceKrw, &p.ImagePath, &p.Category, &p.Brand)
	return p, err
}
