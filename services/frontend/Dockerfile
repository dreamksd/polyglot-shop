# 빌드 컨텍스트는 저장소 루트다: docker build -f services/frontend/Dockerfile .
FROM golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS base
RUN apk add --no-cache protoc=~31.1 protobuf-dev=~31.1
RUN go install google.golang.org/protobuf/cmd/protoc-gen-go@v1.36.12 \
 && go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@v1.6.2
# 모든 단계가 같은 옵션을 써야 컴파일 결과를 함께 쓴다.
ENV CGO_ENABLED=0 GOFLAGS=-trimpath
WORKDIR /src/services/frontend

FROM base AS source
COPY services/frontend/go.mod services/frontend/go.sum ./
RUN go mod download
COPY protos /src/protos
RUN for name in catalog user; do \
      file=shop/$name/v1/$name.proto package=polyglot-shop/frontend/internal/genproto/${name}v1; \
      protoc -I /src/protos \
        --go_out=. --go_opt=module=polyglot-shop/frontend --go_opt=M$file=$package \
        --go-grpc_out=. --go-grpc_opt=module=polyglot-shop/frontend --go-grpc_opt=M$file=$package \
        $file || exit 1; \
    done
# 의존성을 미리 컴파일해 두면 소스만 바뀐 빌드가 빨라진다. 목록에서 빠져도 결과는 같다.
RUN go build ./internal/genproto/... net/http html/template \
      go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp \
      go.opentelemetry.io/contrib/instrumentation/google.golang.org/grpc/otelgrpc \
      go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracegrpc \
      go.opentelemetry.io/otel/exporters/otlp/otlpmetric/otlpmetricgrpc
COPY services/frontend ./

# test.sh가 실행하는 단계
FROM source AS test
# 컴파일만 해 둔다. 실제 검사는 컨테이너를 실행할 때마다 한다.
RUN go vet ./... && go test -run '^$' ./... >/dev/null
CMD ["sh", "-c", "bad=$(gofmt -l cmd internal *.go); [ -z \"$bad\" ] || { echo \"gofmt 필요: $bad\"; exit 1; }; go vet ./... && go test -count=1 ./..."]

FROM source AS build
ARG GIT_SHA=dev
RUN go build -ldflags="-s -w -X main.version=${GIT_SHA}" -o /out/frontend ./cmd/frontend

FROM source AS build-fakecatalog
RUN go build -o /out/fakecatalog ./cmd/fakecatalog

FROM source AS build-fakeuser
RUN go build -o /out/fakeuser ./cmd/fakeuser

# 화면 확인용 가짜 catalog와 user. 배포하지 않는다.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5 AS fakecatalog
COPY --from=build-fakecatalog /out/fakecatalog /fakecatalog
ENTRYPOINT ["/fakecatalog"]

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5 AS fakeuser
COPY --from=build-fakeuser /out/fakeuser /fakeuser
ENTRYPOINT ["/fakeuser"]

FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5 AS runtime
COPY --from=build /out/frontend /frontend
USER 65532:65532
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 CMD ["/frontend", "healthcheck"]
ENTRYPOINT ["/frontend"]
