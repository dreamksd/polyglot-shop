# 빌드 컨텍스트는 저장소 루트다: docker build -f services/order/Dockerfile .
#
# Compose 헬스체크:
#   test: ["CMD", "/usr/bin/java", "@/app/healthcheck.args"]
FROM maven:3.10.3-eclipse-temurin-25-noble@sha256:368e0d0a7af93e9e47ee63b22111597e2c884523b01984005ff02af95c0bd015 AS build
WORKDIR /src/services/order
ENV MAVEN_OPTS="-Xmx512m -XX:+UseSerialGC -XX:TieredStopAtLevel=1"
COPY protos /src/protos
COPY services/order/pom.xml ./
COPY services/order/src src
# 테스트는 컴파일만 하고 실행은 DB가 있는 test.sh에서 한다.
RUN --mount=type=cache,id=order-maven,target=/root/.m2 mvn -B -q -ntp -DskipTests package

# test.sh가 실행한다. TEST_DATABASE_URL이 필요하다.
FROM build AS test
USER 65532:65532
ENTRYPOINT ["java", "-XX:+UseSerialGC", "-Xmx384m", "--sun-misc-unsafe-memory-access=allow", "--enable-native-access=ALL-UNNAMED", \
    "-Djava.util.logging.config.file=target/test-classes/logging.properties", "-cp", "target/test-classes:target/classes:target/test-lib/*"]
CMD ["org.junit.platform.console.ConsoleLauncher", "execute", "--scan-classpath=target/test-classes", "--disable-banner", "--fail-if-no-tests", "--details=tree"]

FROM gcr.io/distroless/java25-debian13:nonroot@sha256:1824306a43ade0e23658a606e8b6bd4422778a5e5d437cfc7c4035dce32396ca AS runtime
WORKDIR /app
COPY --from=build /src/services/order/target/lib lib
COPY services/order/java.args services/order/healthcheck.args ./
COPY --from=build /src/services/order/target/order.jar order.jar
ARG GIT_SHA=dev
ENV SERVICE_VERSION=$GIT_SHA
USER 65532:65532
EXPOSE 50051
ENTRYPOINT ["/usr/bin/java", "@/app/java.args"]
