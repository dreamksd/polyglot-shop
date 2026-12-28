package shop.order;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import io.grpc.Deadline;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.metrics.DoubleHistogram;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.SQLTransientException;
import java.util.List;
import java.util.concurrent.Semaphore;
import java.util.concurrent.TimeUnit;

/**
 * 요청 처리용 연결 풀. 모든 작업은 마감 시각을 받고, 그때까지 답이 없으면 연결을 끊는다. SQL은 기록하지만
 * 매개변수는 기록하지 않는다.
 */
final class Database implements AutoCloseable {
    // 상태 확인 전용 연결(Probe) 하나를 더해 8개다.
    private static final int MAX_CONNECTIONS = 7;
    private static final long CONNECT_TIMEOUT_MS = 1000;
    private static final long VALIDATION_TIMEOUT_MS = 500;

    private static final AttributeKey<String> SYSTEM = AttributeKey.stringKey("db.system.name");
    private static final AttributeKey<String> OPERATION = AttributeKey.stringKey("db.operation.name");
    private static final AttributeKey<String> TEXT = AttributeKey.stringKey("db.query.text");

    private final HikariDataSource pool;
    // 풀은 요청마다 다른 시간만큼 기다릴 수 없어서 여기서 먼저 기다린다.
    private final Semaphore connections = new Semaphore(MAX_CONNECTIONS, true);
    private final Telemetry telemetry;
    private final DoubleHistogram duration;

    interface Reader<T> {
        T read(ResultSet rows) throws SQLException;
    }

    private interface Work<T> {
        T run() throws SQLException;
    }

    Database(DatabaseConfig config, Telemetry telemetry) {
        this.telemetry = telemetry;
        this.duration = telemetry.duration("db.client.operation.duration", List.of(0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1.0, 5.0, 10.0));
        var settings = new HikariConfig();
        settings.setPoolName(Telemetry.SERVICE_NAME);
        settings.setJdbcUrl(config.url());
        settings.setDataSourceProperties(config.withTimeouts(2, 5));
        settings.setMaximumPoolSize(MAX_CONNECTIONS);
        settings.setMinimumIdle(1);
        settings.setIdleTimeout(60_000);
        settings.setConnectionTimeout(CONNECT_TIMEOUT_MS);
        settings.setValidationTimeout(VALIDATION_TIMEOUT_MS);
        settings.setInitializationFailTimeout(-1);
        this.pool = new HikariDataSource(settings);
    }

    /** 문장 하나를 실행한다. name은 추적에 보일 이름이다. 예: "SELECT orders" */
    <T> T query(Deadline deadline, String name, String sql, Reader<T> reader, Object... params) {
        try (var lease = new Lease(deadline)) {
            return traced(name, sql, () -> execute(lease.connection, deadline, sql, reader, params));
        }
    }

    /** 결과가 없는 문장 하나를 실행한다. */
    void update(Deadline deadline, String name, String sql, Object... params) {
        query(deadline, name, sql, _ -> null, params);
    }

    /** 주기적으로 실행하는 조회. 추적과 지표를 채우지 않도록 계측하지 않는다. */
    <T> T queryQuietly(Deadline deadline, String sql, Reader<T> reader, Object... params) {
        try (var lease = new Lease(deadline)) {
            return translated(() -> execute(lease.connection, deadline, sql, reader, params));
        }
    }

    Transaction begin(Deadline deadline) {
        return new Transaction(deadline);
    }

    /** 커밋하지 않고 닫으면 되돌린다. */
    final class Transaction implements AutoCloseable {
        private final Deadline deadline;
        private final Lease lease;

        private Transaction(Deadline deadline) {
            this.deadline = deadline;
            this.lease = new Lease(deadline);
            try {
                translated(() -> {
                    lease.connection.setAutoCommit(false);
                    return null;
                });
            } catch (RuntimeException e) {
                lease.close();
                throw e;
            }
        }

        <T> T query(String name, String sql, Reader<T> reader, Object... params) {
            return traced(name, sql, () -> execute(lease.connection, deadline, sql, reader, params));
        }

        void update(String name, String sql, Object... params) {
            query(name, sql, _ -> null, params);
        }

        void commit() {
            traced("COMMIT", "COMMIT", () -> {
                limit(lease.connection, deadline);
                lease.connection.commit();
                return null;
            });
        }

        @Override
        public void close() {
            lease.close(); // 풀이 커밋하지 않은 내용을 되돌린다.
        }
    }

    /** 풀에서 빌린 연결 */
    private final class Lease implements AutoCloseable {
        private final Connection connection;

        Lease(Deadline deadline) {
            try {
                if (!connections.tryAcquire(deadline.timeRemaining(TimeUnit.MILLISECONDS), TimeUnit.MILLISECONDS)) {
                    throw new DatabaseUnavailable("DB 연결이 모두 사용 중", null);
                }
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new DatabaseUnavailable("DB 연결을 기다리다 중단됨", e);
            }
            try {
                connection = translated(pool::getConnection);
            } catch (RuntimeException | Error e) {
                connections.release();
                throw e;
            }
        }

        @Override
        public void close() {
            try {
                connection.close();
            } catch (SQLException e) {
                // 끊긴 연결은 풀이 버린다. 서버도 연결이 끊기면 되돌린다.
            } finally {
                connections.release();
            }
        }
    }

    private static <T> T execute(Connection connection, Deadline deadline, String sql, Reader<T> reader, Object... params) throws SQLException {
        limit(connection, deadline);
        try (var statement = connection.prepareStatement(sql)) {
            bind(connection, statement, params);
            if (!statement.execute()) return reader.read(null);
            try (var rows = statement.getResultSet()) {
                return reader.read(rows);
            }
        }
    }

    private static void bind(Connection connection, PreparedStatement statement, Object... params) throws SQLException {
        for (int i = 0; i < params.length; i++) {
            switch (params[i]) {
                case String[] values -> statement.setArray(i + 1, connection.createArrayOf("text", values));
                case Long[] values -> statement.setArray(i + 1, connection.createArrayOf("bigint", values));
                case Integer[] values -> statement.setArray(i + 1, connection.createArrayOf("integer", values));
                default -> statement.setObject(i + 1, params[i]);
            }
        }
    }

    /** 남은 시간 안에 답이 없으면 연결을 끊게 한다. 이미 지났으면 아무것도 보내지 않는다. */
    private static void limit(Connection connection, Deadline deadline) throws SQLException {
        long left = deadline.timeRemaining(TimeUnit.MILLISECONDS);
        if (left <= 0) throw new SQLTransientException("제한 시간이 지남");
        connection.setNetworkTimeout(Runnable::run, (int) left);
    }

    private <T> T traced(String name, String sql, Work<T> work) {
        var operation = name.split(" ")[0];
        var span = telemetry.tracer.spanBuilder(name).setSpanKind(SpanKind.CLIENT)
                .setAttribute(SYSTEM, "postgresql").setAttribute(OPERATION, operation).setAttribute(TEXT, sql).startSpan();
        long begin = System.nanoTime();
        try {
            return translated(work);
        } catch (RuntimeException e) {
            span.setStatus(StatusCode.ERROR);
            throw e;
        } finally {
            duration.record((System.nanoTime() - begin) / 1e9, Attributes.of(SYSTEM, "postgresql", OPERATION, operation));
            span.end();
        }
    }

    private static <T> T translated(Work<T> work) {
        try {
            return work.run();
        } catch (SQLException e) {
            if (isUnavailable(e)) throw new DatabaseUnavailable("DB를 사용할 수 없음", e);
            throw new IllegalStateException("쿼리 실패", e);
        }
    }

    private static boolean isUnavailable(SQLException e) {
        var state = e.getSQLState();
        if (e instanceof SQLTransientException || state == null) return true;
        // 연결 오류, 자원 부족, 서버 종료·취소, 잠금 대기 시간 초과
        return state.startsWith("08") || state.startsWith("53") || state.startsWith("57") || state.equals("55P03");
    }

    @Override
    public void close() {
        pool.close();
    }

    /** 상태 확인 전용 연결 하나. 풀이 가득 차도 확인할 수 있고, 추적과 지표를 채우지 않는다. */
    static final class Probe implements AutoCloseable {
        private final DatabaseConfig config;
        private Connection connection;

        Probe(DatabaseConfig config) {
            this.config = config;
        }

        void ping() throws SQLException {
            try {
                if (connection == null) connection = config.connect(1, 1);
                try (var statement = connection.createStatement()) {
                    statement.execute("SELECT 1");
                }
            } catch (SQLException e) {
                close();
                throw e;
            }
        }

        @Override
        public void close() {
            var closing = connection;
            connection = null;
            try {
                if (closing != null) closing.close();
            } catch (SQLException e) {
                // 이미 끊겼다.
            }
        }
    }
}
