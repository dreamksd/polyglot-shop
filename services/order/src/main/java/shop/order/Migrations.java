package shop.order;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.sql.Connection;
import java.sql.SQLException;
import java.time.Duration;
import java.util.List;

/** 시작할 때 아직 적용하지 않은 마이그레이션을 적용한다. */
final class Migrations {
    /** src/main/resources/migrations의 파일을 적용할 순서대로 적는다. */
    static final List<String> FILES = List.of("0001_create_orders.sql");

    private static final int CONNECT_SECONDS = 3;
    private static final int MIGRATION_SECONDS = 60;
    private static final Duration RETRY_INTERVAL = Duration.ofMillis(500);
    // 여러 인스턴스가 동시에 시작해도 마이그레이션은 하나씩 실행한다.
    private static final long LOCK = 7_205_003;

    private Migrations() {}

    /** maxWait 동안 접속을 재시도한다. */
    static void apply(DatabaseConfig config, Duration maxWait, Log log) throws SQLException, InterruptedException {
        try (var connection = connect(config, maxWait, log)) {
            // 전체를 한 트랜잭션으로 묶어 중간 상태가 남지 않게 한다. 실패하면 연결을 닫을 때 되돌려진다.
            connection.setAutoCommit(false);
            try (var statement = connection.createStatement();
                    var record = connection.prepareStatement("INSERT INTO schema_migrations (version) VALUES (?) ON CONFLICT DO NOTHING")) {
                statement.execute("SELECT pg_advisory_xact_lock(" + LOCK + ")");
                statement.execute("""
                        CREATE TABLE IF NOT EXISTS schema_migrations (
                            version    text PRIMARY KEY,
                            applied_at timestamptz NOT NULL DEFAULT now()
                        )""");
                for (var file : FILES) {
                    record.setString(1, file);
                    if (record.executeUpdate() == 0) continue;
                    statement.execute(read(file));
                    log.info("마이그레이션 적용", "version", file);
                }
            }
            connection.commit();
        }
    }

    private static Connection connect(DatabaseConfig config, Duration maxWait, Log log) throws SQLException, InterruptedException {
        long deadline = System.nanoTime() + maxWait.toNanos();
        while (true) {
            try {
                config.connect(CONNECT_SECONDS, CONNECT_SECONDS).close();
                return config.connect(CONNECT_SECONDS, MIGRATION_SECONDS);
            } catch (SQLException e) {
                log.warn("DB 접속 대기 중", "error", Log.describe(e));
                if (System.nanoTime() + RETRY_INTERVAL.toNanos() >= deadline) throw new SQLException("DB에 접속하지 못함", e);
                Thread.sleep(RETRY_INTERVAL);
            }
        }
    }

    private static String read(String file) {
        try (var in = Migrations.class.getResourceAsStream("/migrations/" + file)) {
            if (in == null) throw new IllegalStateException("마이그레이션 파일이 없음: " + file);
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new UncheckedIOException(e);
        }
    }
}
