package shop.order;

import java.net.URI;
import java.net.URISyntaxException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.util.Properties;

/** 접속 주소와 계정. 다른 서비스와 같은 postgres:// 주소를 JDBC 설정으로 바꾼다. */
record DatabaseConfig(String url, Properties properties) {
    private static final String INVALID = "DATABASE_URL이 없거나 형식이 올바르지 않습니다";

    /** 주소에 비밀번호가 없으면 password를 쓴다. 오류에는 비밀번호가 있을 수 있는 원문을 넣지 않는다. */
    static DatabaseConfig parse(String databaseUrl, String password) {
        URI uri;
        try {
            uri = new URI(databaseUrl);
        } catch (URISyntaxException e) {
            throw new IllegalArgumentException(INVALID);
        }
        boolean postgres = "postgres".equals(uri.getScheme()) || "postgresql".equals(uri.getScheme());
        if (!postgres || uri.getHost() == null || uri.getRawUserInfo() == null || uri.getPath().length() < 2) {
            throw new IllegalArgumentException(INVALID);
        }
        var account = uri.getRawUserInfo().split(":", 2);
        var properties = new Properties();
        properties.setProperty("user", decode(account[0]));
        properties.setProperty("password", account.length == 2 ? decode(account[1]) : password);
        properties.setProperty("ApplicationName", Telemetry.SERVICE_NAME);
        properties.setProperty("tcpKeepAlive", "true");
        properties.setProperty("logServerErrorDetail", "false"); // 오류 문구에 저장하려던 값을 넣지 않는다.
        if (uri.getRawQuery() != null) {
            for (var parameter : uri.getRawQuery().split("&")) {
                if (!parameter.startsWith("sslmode=")) throw new IllegalArgumentException("DATABASE_URL에는 sslmode만 지정할 수 있습니다");
                properties.setProperty("sslmode", decode(parameter.substring("sslmode=".length())));
            }
        }
        int port = uri.getPort() == -1 ? 5432 : uri.getPort();
        return new DatabaseConfig("jdbc:postgresql://" + uri.getHost() + ":" + port + uri.getRawPath(), properties);
    }

    private static String decode(String value) {
        return URLDecoder.decode(value.replace("+", "%2B"), StandardCharsets.UTF_8);
    }

    /** 접속과 응답을 기다리는 시간(초)을 정한 설정 */
    Properties withTimeouts(int connectSeconds, int readSeconds) {
        var copy = new Properties();
        copy.putAll(properties);
        copy.setProperty("connectTimeout", String.valueOf(connectSeconds));
        copy.setProperty("socketTimeout", String.valueOf(readSeconds));
        return copy;
    }

    Connection connect(int connectSeconds, int readSeconds) throws SQLException {
        return DriverManager.getConnection(url, withTimeouts(connectSeconds, readSeconds));
    }
}
