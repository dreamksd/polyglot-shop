// Package database는 PostgreSQL 접속 설정과 마이그레이션을 맡는다.
package database

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"time"

	"github.com/exaring/otelpgx"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"polyglot-shop/productcatalog/migrations"
)

const (
	attemptTimeout   = 3 * time.Second
	retryInterval    = 500 * time.Millisecond
	migrationTimeout = 60 * time.Second
	// 여러 인스턴스가 동시에 시작해도 마이그레이션은 하나씩 실행한다.
	migrationLock = 7_205_001
)

// ParseConfig는 접속 주소를 해석한다. 오류에는 비밀번호가 섞일 수 있는 원문을 넣지 않는다.
func ParseConfig(url string) (*pgxpool.Config, error) {
	cfg, err := pgxpool.ParseConfig(url)
	if url == "" || err != nil {
		return nil, errors.New("DATABASE_URL이 없거나 형식이 올바르지 않습니다")
	}
	cfg.ConnConfig.ConnectTimeout = attemptTimeout
	return cfg, nil
}

// NewPool은 요청 처리용 연결 풀을 만든다. 쿼리와 풀 상태를 계측한다.
func NewPool(ctx context.Context, base *pgxpool.Config) (*pgxpool.Pool, error) {
	cfg := base.Copy()
	cfg.ConnConfig.Tracer = otelpgx.NewTracer()
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		return nil, err
	}
	if err := otelpgx.RecordStats(pool); err != nil {
		pool.Close()
		return nil, err
	}
	return pool, nil
}

// NewProbePool은 상태 확인 전용 연결 하나를 만든다.
// 주기적인 확인이 추적과 지표를 채우지 않도록 계측하지 않는다.
func NewProbePool(ctx context.Context, base *pgxpool.Config) (*pgxpool.Pool, error) {
	cfg := base.Copy()
	cfg.MinConns = 0
	cfg.MinIdleConns = 0
	cfg.MaxConns = 1
	return pgxpool.NewWithConfig(ctx, cfg)
}

// Migrate는 maxWait 동안 접속을 재시도한 뒤 아직 적용하지 않은 마이그레이션을 적용한다.
func Migrate(ctx context.Context, cfg *pgxpool.Config, maxWait time.Duration, log *slog.Logger) error {
	conn, err := connect(ctx, cfg.ConnConfig, maxWait, log)
	if err != nil {
		return err
	}
	defer conn.Close(context.WithoutCancel(ctx))

	ctx, cancel := context.WithTimeout(ctx, migrationTimeout)
	defer cancel()
	// 전체를 한 트랜잭션으로 묶어 중간 상태가 남지 않게 한다.
	return pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error { return apply(ctx, tx, log) })
}

func connect(ctx context.Context, cfg *pgx.ConnConfig, maxWait time.Duration, log *slog.Logger) (*pgx.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, maxWait)
	defer cancel()
	for {
		conn, err := pgx.ConnectConfig(ctx, cfg)
		if err == nil {
			return conn, nil
		}
		log.WarnContext(ctx, "DB 접속 대기 중", "error", err.Error())
		select {
		case <-ctx.Done():
			return nil, fmt.Errorf("DB에 접속하지 못함: %w", err)
		case <-time.After(retryInterval):
		}
	}
}

func apply(ctx context.Context, tx pgx.Tx, log *slog.Logger) error {
	if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock($1)", migrationLock); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (
		version    text PRIMARY KEY,
		applied_at timestamptz NOT NULL DEFAULT now()
	)`); err != nil {
		return err
	}
	files, err := fs.Glob(migrations.FS, "*.sql") // 이름순으로 정렬되어 나온다.
	if err != nil {
		return err
	}
	for _, name := range files {
		tag, err := tx.Exec(ctx, "INSERT INTO schema_migrations (version) VALUES ($1) ON CONFLICT DO NOTHING", name)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			continue
		}
		sql, err := migrations.FS.ReadFile(name)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, string(sql)); err != nil {
			return fmt.Errorf("마이그레이션 %s: %w", name, err)
		}
		log.InfoContext(ctx, "마이그레이션 적용", "version", name)
	}
	return nil
}
