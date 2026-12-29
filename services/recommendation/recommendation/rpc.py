"""gRPC 서버와 클라이언트의 추적, 지표, 로그. 메서드와 결과 코드만 남기고 요청 내용은 남기지 않는다."""

import time
from collections.abc import Awaitable, Callable
from typing import Any

import grpc
from opentelemetry.context import Context
from opentelemetry.trace import Span, SpanKind, Status, StatusCode as SpanStatus
from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator

from . import log
from .telemetry import Telemetry

Code = grpc.StatusCode
_SERVER_ERRORS = {Code.INTERNAL, Code.UNAVAILABLE}
_propagator = TraceContextTextMapPropagator()


class RpcError(Exception):
    """호출자에게 그대로 전하는 오류. 문구에 요청 내용이나 내부 주소를 넣지 않는다."""

    def __init__(self, code: grpc.StatusCode, message: str):
        super().__init__(message)
        self.code, self.message = code, message


class Rpc:
    def __init__(self, telemetry: Telemetry):
        self._tracer = telemetry.tracer
        self._server = telemetry.duration("rpc.server.call.duration")
        self._client = telemetry.duration("rpc.client.call.duration")

    def _start(self, method: str, kind: SpanKind, parent: Context | None):
        # 예외의 문구가 추적에 남지 않게 자동 기록을 끈다.
        return self._tracer.start_as_current_span(
            method, parent, kind, {"rpc.system.name": "grpc", "rpc.method": method},
            record_exception=False, set_status_on_exception=False,
        )

    @staticmethod
    def _finish(span: Span, histogram, method: str, code: grpc.StatusCode, begin: float, failed: bool) -> float:
        seconds = time.monotonic() - begin
        histogram.record(seconds, {"rpc.system.name": "grpc", "rpc.method": method, "rpc.status_code": code.name})
        span.set_attribute("rpc.status_code", code.name)
        if failed:
            span.set_status(Status(SpanStatus.ERROR))
        return seconds

    def server(self, method: str, handle: Callable[[Any, float | None], Awaitable[Any]]):
        """요청 처리 함수를 gRPC 핸들러로 감싼다. handle은 요청과 호출자의 남은 시간(초)을 받는다."""

        async def handler(request, context: grpc.aio.ServicerContext):
            begin = time.monotonic()
            parent = _propagator.extract(dict(context.invocation_metadata() or ()), Context())
            response, error, code = None, None, Code.CANCELLED  # 호출자가 떠나면 CancelledError가 난다.
            with self._start(method, SpanKind.SERVER, parent) as span:
                try:
                    response = await handle(request, context.time_remaining())
                    code = Code.OK
                except RpcError as e:
                    error, code = e, e.code
                except Exception:
                    log.exception("요청 처리 실패")
                    error, code = RpcError(Code.INTERNAL, "요청을 처리하지 못했습니다"), Code.INTERNAL
                finally:
                    failed = code in _SERVER_ERRORS
                    seconds = self._finish(span, self._server, method, code, begin, failed)
                    write = log.error if failed else log.info
                    write("요청 처리", method=method, code=code.name, duration_ms=round(seconds * 1000, 3))
            if error:
                await context.abort(error.code, error.message)
            return response

        return handler

    async def call(self, method: str, stub: Callable[..., Awaitable[Any]], request: Any, timeout: float) -> Any:
        begin = time.monotonic()
        code = Code.CANCELLED
        with self._start(method, SpanKind.CLIENT, None) as span:
            headers: dict[str, str] = {}
            _propagator.inject(headers)
            try:
                response = await stub(request, timeout=timeout, metadata=tuple(headers.items()))
                code = Code.OK
                return response
            except grpc.aio.AioRpcError as e:
                code = e.code()
                raise
            finally:
                self._finish(span, self._client, method, code, begin, failed=code is not Code.OK)
