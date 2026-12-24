package catalog

import (
	"context"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	catalogv1 "polyglot-shop/productcatalog/internal/genproto/catalogv1"
)

const (
	columns = "id, name, description, price_krw, image_path, category"
	// LIKE 대신 strpos를 써서 %와 _도 글자 그대로 찾는다.
	matches = `($1 = '' OR strpos(lower(name), lower($1)) > 0 OR strpos(lower(description), lower($1)) > 0)`
)

type store struct{ pool *pgxpool.Pool }

func (s store) list(ctx context.Context, query string, limit, offset int32) ([]*catalogv1.Product, int32, error) {
	var total int32
	if err := s.pool.QueryRow(ctx, "SELECT count(*) FROM products WHERE "+matches, query).Scan(&total); err != nil {
		return nil, 0, err
	}
	rows, err := s.pool.Query(ctx, "SELECT "+columns+" FROM products WHERE "+matches+
		" ORDER BY id LIMIT $2 OFFSET $3", query, limit, offset)
	if err != nil {
		return nil, 0, err
	}
	products, err := pgx.CollectRows(rows, scan)
	return products, total, err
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
	err := row.Scan(&p.Id, &p.Name, &p.Description, &p.PriceKrw, &p.ImagePath, &p.Category)
	return p, err
}
