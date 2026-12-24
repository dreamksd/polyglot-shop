# 빌드 컨텍스트는 저장소 루트다: docker build -f services/productcatalog/Dockerfile .
FROM golang:1.27.5-trixie@sha256:9e90ede802d84ae4c908cea5ebd9751386bd5c925d94e51c45b38844341e4e50 AS base
ENV GOTOOLCHAIN=local

FROM base AS proto
ADD --checksum=sha256:46f17ec11a31c78aee697c1e588924b8a3c85d72ffbd10690f6b617a331e4bd8 \
    https://github.com/protocolbuffers/protobuf/releases/download/v37.1/protoc-37.1-linux-x86_64.zip /tmp/protoc.zip
RUN python3 -m zipfile -e /tmp/protoc.zip /opt/protoc
RUN chmod +x /opt/protoc/bin/protoc \
    && go install google.golang.org/protobuf/cmd/protoc-gen-go@v1.36.12 \
    && go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@v1.6.2
COPY protos /protos
RUN mkdir -p /out/catalogv1 \
    && pkg='polyglot-shop/productcatalog/internal/genproto/catalogv1' \
    && proto='shop/catalog/v1/catalog.proto' \
    && /opt/protoc/bin/protoc -I /protos \
        --go_out=/out --go_opt=module=polyglot-shop/productcatalog/internal/genproto --go_opt="M$proto=$pkg" \
        --go-grpc_out=/out --go-grpc_opt=module=polyglot-shop/productcatalog/internal/genproto --go-grpc_opt="M$proto=$pkg" \
        "$proto"

FROM base AS source
WORKDIR /src
COPY services/productcatalog/go.mod services/productcatalog/go.sum ./
RUN go mod download
COPY services/productcatalog/ ./
RUN rm -rf internal/genproto
COPY --from=proto /out/ internal/genproto/

# test.sh가 실행한다. TEST_DATABASE_URL이 필요하다.
FROM source AS test
RUN --mount=type=cache,id=productcatalog-go-build,target=/root/.cache/go-build \
    test -z "$(gofmt -l cmd internal migrations)" && go mod verify && go vet ./... \
    && go test -race -c -o /app.test ./internal/app
CMD ["/app.test", "-test.v", "-test.timeout=5m"]

FROM source AS build
ARG GIT_SHA=dev
RUN --mount=type=cache,id=productcatalog-go-build,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w -X main.version=$GIT_SHA" \
    -o /productcatalog ./cmd/productcatalog

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5 AS runtime
COPY --from=build /productcatalog /productcatalog
USER 65532:65532
EXPOSE 50051
ENTRYPOINT ["/productcatalog"]
