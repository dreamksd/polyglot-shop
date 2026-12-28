# 빌드 컨텍스트는 저장소 루트다: docker build -f services/cart/Dockerfile .
#
# Compose 헬스체크:
#   test: ["CMD", "/app/cart", "healthcheck"]
FROM mcr.microsoft.com/dotnet/sdk:10.0.405-resolute@sha256:2f692499d06717e99ff5015fa81fb7b62850abcff58bb3934f453d1c3c300995 AS build
# 작은 컴퓨터에서 메모리를 아끼려고 빌드 서버를 남기지 않고 한 번에 하나씩 빌드한다.
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 MSBUILDDISABLENODEREUSE=1 UseSharedCompilation=false
WORKDIR /repo/services/cart
COPY services/cart/Directory.Build.props ./
COPY services/cart/src/Cart.csproj services/cart/src/packages.lock.json src/
RUN dotnet restore src --locked-mode
COPY protos/shop/cart /repo/protos/shop/cart
COPY services/cart/src src
RUN dotnet publish src -c Release --no-restore -m:1 -o /out

# test.sh가 실행한다. REDIS_ADDR이 필요하다.
FROM build AS test-build
COPY services/cart/tests/Cart.Tests.csproj services/cart/tests/packages.lock.json tests/
RUN dotnet restore tests --locked-mode
COPY services/cart/tests tests
RUN dotnet publish tests -c Release --no-restore -m:1 -o /tests

FROM mcr.microsoft.com/dotnet/aspnet:10.0.16-resolute-chiseled@sha256:46ef8465d7570b0068477c94d96184cd7eab8c2413050aa7ea1f9f92e7018c9a AS test
WORKDIR /tests
COPY --from=test-build /tests ./
ENTRYPOINT ["/tests/Cart.Tests"]

FROM mcr.microsoft.com/dotnet/aspnet:10.0.16-resolute-chiseled@sha256:46ef8465d7570b0068477c94d96184cd7eab8c2413050aa7ea1f9f92e7018c9a AS runtime
WORKDIR /app
COPY --from=build /out ./
ARG GIT_SHA=dev
ENV SERVICE_VERSION=$GIT_SHA
# 진단 소켓은 /tmp에 파일을 만들어야 해서 읽기 전용 파일 시스템에서 쓸 수 없다.
ENV DOTNET_EnableDiagnostics=0
USER 1654:1654
EXPOSE 50051
ENTRYPOINT ["/app/cart"]
