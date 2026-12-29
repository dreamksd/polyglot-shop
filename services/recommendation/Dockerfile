# 빌드 컨텍스트는 저장소 루트다: docker build -f services/recommendation/Dockerfile .
#
# Compose 헬스체크:
#   test: ["CMD", "python3", "-m", "recommendation", "healthcheck"]
#
# requirements*.txt는 requirements*.in에서 만든다. services/recommendation에서 두 파일을 차례로:
#   docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD:/w" -w /w ghcr.io/astral-sh/uv:0.14.0-python3.15-trixie-slim \
#     uv pip compile --universal --generate-hashes --no-annotate --no-header requirements.in -o requirements.txt
#   (requirements-build.in은 -c requirements.txt를 더한다)
FROM python:3.15.3-slim-trixie@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a AS base
ENV PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore
WORKDIR /app
COPY services/recommendation/requirements.txt ./
RUN --mount=type=cache,id=recommendation-pip,target=/root/.cache/pip \
    pip install -q --require-hashes --only-binary :all: -r requirements.txt

FROM base AS build
COPY services/recommendation/requirements-build.txt ./
RUN --mount=type=cache,id=recommendation-pip,target=/root/.cache/pip \
    pip install -q --require-hashes --only-binary :all: -r requirements-build.txt
COPY protos protos
RUN mkdir /out && python3 -m grpc_tools.protoc -I protos --python_out=/out --grpc_python_out=/out \
    shop/catalog/v1/catalog.proto shop/recommendation/v1/recommendation.proto
COPY services/recommendation/recommendation /out/recommendation
# 읽기 전용 파일 시스템에서는 실행할 때 만들 수 없으므로 미리 컴파일한다.
RUN python3 -m compileall -q /out

# test.sh가 실행한다.
FROM base AS test
COPY --from=build /out ./
COPY services/recommendation/tests tests
USER 65532:65532
CMD ["python3", "-m", "unittest", "-v"]

FROM base AS runtime
COPY --from=build /out ./
ARG GIT_SHA=dev
ENV SERVICE_VERSION=$GIT_SHA
USER 65532:65532
EXPOSE 50051
ENTRYPOINT ["python3", "-m", "recommendation"]
