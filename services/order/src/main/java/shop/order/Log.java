package shop.order;

import io.opentelemetry.api.trace.Span;
import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.sql.SQLException;
import java.time.Instant;
import java.util.function.Consumer;
import java.util.logging.Handler;
import java.util.logging.Level;
import java.util.logging.LogManager;
import java.util.logging.LogRecord;
import java.util.logging.Logger;
import java.util.logging.SimpleFormatter;

/** 한 줄 JSON 로거. 요청 처리 중이면 trace_id와 span_id를 붙인다. */
final class Log {
    private final Consumer<String> out;
    private final String service;

    /** out은 줄바꿈으로 끝나는 한 줄을 받는다. */
    Log(Consumer<String> out, String service) {
        this.out = out;
        this.service = service;
    }

    static Log toStdout(String service) {
        var stdout = new FileOutputStream(FileDescriptor.out);
        return new Log(line -> {
            try {
                stdout.write(line.getBytes(StandardCharsets.UTF_8)); // 한 번에 써서 줄이 섞이지 않는다.
            } catch (IOException e) {
                throw new UncheckedIOException(e);
            }
        }, service);
    }

    /** fields는 이름과 값을 번갈아 적는다. */
    void info(String msg, Object... fields) {
        write("INFO", msg, fields);
    }

    void warn(String msg, Object... fields) {
        write("WARN", msg, fields);
    }

    void error(String msg, Object... fields) {
        write("ERROR", msg, fields);
    }

    private void write(String level, String msg, Object... fields) {
        var json = new StringBuilder("{");
        field(json, "time", Instant.now());
        field(json, "level", level);
        field(json, "msg", msg);
        field(json, "service", service);
        for (int i = 0; i < fields.length; i += 2) field(json, (String) fields[i], fields[i + 1]);
        var span = Span.current().getSpanContext();
        if (span.isValid()) {
            field(json, "trace_id", span.getTraceId());
            field(json, "span_id", span.getSpanId());
        }
        out.accept(json.append("}\n").toString());
    }

    private static void field(StringBuilder json, String name, Object value) {
        if (json.length() > 1) json.append(',');
        string(json, name);
        json.append(':');
        if (value instanceof Number || value instanceof Boolean) json.append(value);
        else string(json, String.valueOf(value));
    }

    private static void string(StringBuilder json, String value) {
        json.append('"');
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            switch (c) {
                case '"' -> json.append("\\\"");
                case '\\' -> json.append("\\\\");
                case '\n' -> json.append("\\n");
                default -> {
                    if (c < 0x20 || Character.isSurrogate(c)) json.append(String.format("\\u%04x", (int) c));
                    else json.append(c);
                }
            }
        }
        json.append('"');
    }

    /** 원인까지 이어 붙인 오류 내용 */
    static String describe(Throwable error) {
        var text = new StringBuilder();
        int depth = 0;
        for (Throwable e = error; e != null && depth < 5; e = e.getCause(), depth++) {
            if (depth > 0) text.append(" <- ");
            text.append(e.getMessage() == null ? e.getClass().getSimpleName() : e.getMessage());
            if (e instanceof SQLException sql && sql.getSQLState() != null) text.append(" (").append(sql.getSQLState()).append(')');
        }
        return text.toString();
    }

    /** 라이브러리의 경고도 다른 로그와 같은 JSON으로 남긴다. */
    void captureLibraryLogs() {
        LogManager.getLogManager().reset();
        var root = Logger.getLogger("");
        root.setLevel(Level.WARNING);
        root.addHandler(new Handler() {
            private final SimpleFormatter formatter = new SimpleFormatter();

            @Override
            public void publish(LogRecord record) {
                if (!isLoggable(record)) return;
                var message = formatter.formatMessage(record);
                if (record.getThrown() != null) message += ": " + describe(record.getThrown());
                message = message.lines().findFirst().orElse(""); // 문구에 스택까지 넣는 라이브러리가 있다.
                var logger = String.valueOf(record.getLoggerName());
                Object[] fields = {"logger", logger, "error", message};
                // 수집기가 멈춰도 서비스는 정상이므로 OpenTelemetry의 오류는 경고로 낮춘다.
                boolean severe = record.getLevel().intValue() >= Level.SEVERE.intValue() && !logger.startsWith("io.opentelemetry.");
                if (severe) error("라이브러리 오류", fields);
                else warn("라이브러리 경고", fields);
            }

            @Override
            public void flush() {}

            @Override
            public void close() {}
        });
    }
}
