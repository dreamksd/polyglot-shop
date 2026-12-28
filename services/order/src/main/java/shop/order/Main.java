package shop.order;

import java.time.Duration;
import java.util.regex.Pattern;

/**
 * order는 주문 gRPC 서비스다.
 *
 * <p>{@code healthcheck} 인자를 주면 실행 중인 서비스의 상태를 확인해 종료 코드로 알린다.
 */
public final class Main {
    private static final Pattern ADDRESS = Pattern.compile("[A-Za-z0-9.-]+:[0-9]{1,5}");

    private Main() {}

    public static void main(String[] args) {
        if (args.length == 1 && args[0].equals("healthcheck")) {
            Runtime.getRuntime().halt(Healthcheck.serving(port()) ? 0 : 1);
        }
        serve();
    }

    private static void serve() {
        var log = Log.toStdout(Telemetry.serviceName(System.getenv()));
        log.captureLibraryLogs();
        Thread.setDefaultUncaughtExceptionHandler((_, e) -> log.error("처리하지 못한 오류", "error", Log.describe(e)));
        var started = new App[1];
        // JVM은 SIGTERM을 받으면 이 스레드를 실행한 뒤 143으로 끝난다. 정상 종료이므로 0으로 끝낸다.
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            App app;
            synchronized (started) {
                app = started[0];
            }
            if (app != null) app.close();
            Runtime.getRuntime().halt(0);
        }));
        try {
            var app = App.start(new App.Options(
                    DatabaseConfig.parse(env("DATABASE_URL", ""), env("PGPASSWORD", "")),
                    address("CART_ADDR"),
                    address("CATALOG_ADDR"),
                    port(),
                    env("SERVICE_VERSION", "dev"),
                    Duration.ofSeconds(30),
                    Duration.ofSeconds(10),
                    System.getenv(),
                    log));
            synchronized (started) {
                started[0] = app;
            }
            Thread.currentThread().join();
        } catch (Exception | LinkageError e) {
            log.error("서비스 종료", "error", Log.describe(e));
            Runtime.getRuntime().halt(1);
        }
    }

    private static String env(String name, String fallback) {
        var value = System.getenv(name);
        return value == null || value.isEmpty() ? fallback : value;
    }

    private static String address(String name) {
        var value = env(name, "");
        if (!ADDRESS.matcher(value).matches()) throw new IllegalArgumentException(name + "이 없거나 '호스트:포트' 형식이 아닙니다");
        return value;
    }

    private static int port() {
        try {
            int port = Integer.parseInt(env("PORT", "50051"));
            if (port >= 1 && port <= 65535) return port;
        } catch (NumberFormatException e) {
            // 아래에서 알린다.
        }
        throw new IllegalArgumentException("PORT는 1에서 65535 사이의 정수여야 합니다");
    }
}
