"""표준 OTEL_* 환경 변수로 추적과 지표를 켠다. OTEL_EXPORTER_OTLP_ENDPOINT가 없으면 아무것도 내보내지 않는다."""

import asyncio
import contextlib
import os
import threading
from collections.abc import Callable

from opentelemetry.metrics import Histogram, Meter, NoOpMeterProvider
from opentelemetry.trace import NoOpTracerProvider, Tracer

from . import log

_SCOPE = "polyglot-shop/recommendation"
_SECONDS = (0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10)
_SHUTDOWN_SECONDS = 3


class Telemetry:
    tracer: Tracer
    meter: Meter

    def __init__(self, version: str):
        self._shutdowns: list[Callable[[], None]] = []
        if not os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT"):
            self.tracer = NoOpTracerProvider().get_tracer(_SCOPE)
            self.meter = NoOpMeterProvider().get_meter(_SCOPE)
            return
        # 끄고 실행할 때는 메모리를 쓰지 않도록 여기서 불러온다.
        from opentelemetry.exporter.otlp.proto.grpc.metric_exporter import OTLPMetricExporter
        from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
        from opentelemetry.sdk.metrics import MeterProvider
        from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
        from opentelemetry.sdk.resources import Resource
        from opentelemetry.sdk.trace import TracerProvider
        from opentelemetry.sdk.trace.export import BatchSpanProcessor

        resource = Resource.create({"service.name": log.service_name(), "service.version": version})
        # exporter는 접속을 기다리지 않으므로 수집기가 없어도 시작이 늦어지지 않는다.
        tracers = TracerProvider(resource=resource, shutdown_on_exit=False)
        tracers.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
        reader = PeriodicExportingMetricReader(OTLPMetricExporter())
        meters = MeterProvider([reader], resource=resource, shutdown_on_exit=False)
        self.tracer = tracers.get_tracer(_SCOPE)
        self.meter = meters.get_meter(_SCOPE)
        self._shutdowns = [tracers.shutdown, meters.shutdown]

    def duration(self, name: str) -> Histogram:
        return self.meter.create_histogram(name, unit="s", explicit_bucket_boundaries_advisory=_SECONDS)

    async def shutdown(self) -> None:
        """남은 추적과 지표를 보낸다. 수집기가 멈춰 있으면 정해진 시간까지만 기다린다."""
        loop = asyncio.get_running_loop()

        def run(shutdown: Callable[[], None], done: asyncio.Event) -> None:
            try:
                shutdown()
            except Exception as e:
                log.warn("남은 추적·지표를 보내지 못함", error=log.describe(e))
            with contextlib.suppress(RuntimeError):  # 기다리지 않고 이미 끝났다.
                loop.call_soon_threadsafe(done.set)

        waiting = []
        for shutdown in self._shutdowns:
            done = asyncio.Event()
            # 늦게 끝나도 프로세스 종료를 막지 않도록 데몬 스레드를 쓴다.
            threading.Thread(target=run, args=(shutdown, done), daemon=True).start()
            waiting.append(done.wait())
        with contextlib.suppress(TimeoutError):
            async with asyncio.timeout(_SHUTDOWN_SECONDS):
                await asyncio.gather(*waiting)
