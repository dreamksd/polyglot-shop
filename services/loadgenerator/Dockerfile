# 빌드 컨텍스트는 저장소 루트다: docker build -f services/loadgenerator/Dockerfile .
#
# 정해진 시간 동안 쇼핑하고 끝나므로 헬스체크가 없다. 설정은 loadgenerator/config.py에 있다.
#
# requirements.txt는 requirements.in에서 만든다. services/loadgenerator에서:
#   docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$PWD:/w" -w /w ghcr.io/astral-sh/uv:0.14.0-python3.15-trixie-slim \
#     uv pip compile --universal --generate-hashes --no-annotate --no-header requirements.in -o requirements.txt
FROM python:3.15.3-slim-trixie@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a AS base
ENV PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_ROOT_USER_ACTION=ignore
WORKDIR /app
COPY services/loadgenerator/requirements.txt ./
RUN --mount=type=cache,id=loadgenerator-pip,target=/root/.cache/pip \
    pip install -q --require-hashes --only-binary :all: -r requirements.txt
COPY services/loadgenerator/loadgenerator loadgenerator
# 읽기 전용 파일 시스템에서는 실행할 때 만들 수 없으므로 미리 컴파일한다.
RUN python3 -m compileall -q loadgenerator

# test.sh가 실행한다.
FROM base AS test
COPY services/loadgenerator/tests tests
USER 65532:65532
CMD ["python3", "-m", "unittest", "-v"]

FROM base AS runtime
ARG GIT_SHA=dev
ENV SERVICE_VERSION=$GIT_SHA
USER 65532:65532
ENTRYPOINT ["python3", "-m", "loadgenerator"]
