# 빌드 컨텍스트는 저장소 루트다: docker build -f services/user/Dockerfile .
#
# Compose 헬스체크:
#   test: ["CMD", "/nodejs/bin/node", "/app/dist/src/main.js", "healthcheck"]
FROM node:26.15.1-trixie-slim@sha256:a74d637856659a6f5bb7e8e815a0c9c0be1901711ae0d0279c1e8a53e8d0c27e AS base
WORKDIR /app
COPY services/user/package.json services/user/package-lock.json ./

FROM base AS production-modules
RUN --mount=type=cache,id=user-npm,target=/root/.npm npm ci --omit=dev --ignore-scripts --no-audit --no-fund

FROM base AS build
RUN --mount=type=cache,id=user-npm,target=/root/.npm npm ci --ignore-scripts --no-audit --no-fund
COPY protos/shop/user protos/shop/user
# 옵션은 src/proto.ts와 같아야 한다.
RUN npx --no-install proto-loader-gen-types --longs=Number --defaults --grpcLib=@grpc/grpc-js \
    --outDir=src/genproto -I protos -- shop/user/v1/user.proto
COPY services/user/ ./
RUN npx --no-install tsc

# test.sh가 실행한다. TEST_DATABASE_URL이 필요하다.
FROM build AS test
USER node
# 한 프로세스에서 여러 서비스를 함께 시험하므로, Argon2 계산이 DB 주소 조회를 막지 않게 스레드를 늘린다.
ENV UV_THREADPOOL_SIZE=16
CMD ["node", "--test", "--test-reporter=spec", "dist/test/*.test.js"]

FROM gcr.io/distroless/nodejs26-debian13:nonroot@sha256:1999add58ac3e8267655ac284abb7a518edd4bc39c2d41fa77beb50844421661 AS runtime
WORKDIR /app
ENV NODE_ENV=production
# glibc는 큰 메모리를 한 번 돌려받으면 다음부터 스레드마다 쌓아 두어, Argon2 계산이 끝난 뒤에도 100MB 넘게 남는다.
# 기준을 고정해 계산이 끝날 때마다 운영체제에 돌려준다.
ENV MALLOC_MMAP_THRESHOLD_=1048576
COPY --from=production-modules /app/node_modules node_modules
COPY services/user/package.json ./
COPY services/user/migrations migrations
COPY protos/shop/user protos/shop/user
COPY --from=build /app/dist/src dist/src
ARG GIT_SHA=dev
ENV SERVICE_VERSION=$GIT_SHA
USER 65532:65532
EXPOSE 50051
# 상한 160MB에는 힙 밖의 Argon2 계산(19MiB × 2)과 헬스체크 프로세스도 들어간다.
ENTRYPOINT ["/nodejs/bin/node", "--max-old-space-size=64", "/app/dist/src/main.js"]
