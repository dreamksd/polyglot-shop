"""한 줄 JSON 로그. 요청 처리 중이면 trace_id와 span_id를 붙인다. 라이브러리의 로그도 같은 모양으로 남긴다."""

import datetime
import json
import logging
import os
import traceback
from typing import TextIO

from opentelemetry import trace

_LEVELS = {logging.WARNING: "WARN", logging.CRITICAL: "ERROR"}
_logger = logging.getLogger("recommendation")


def service_name() -> str:
    return os.environ.get("OTEL_SERVICE_NAME") or "recommendation"


def describe(error: BaseException) -> str:
    return f"{type(error).__name__}: {error}"


class _JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        time = datetime.datetime.fromtimestamp(record.created, datetime.UTC)
        line = {
            "time": time.isoformat(timespec="milliseconds").replace("+00:00", "Z"),
            "level": _LEVELS.get(record.levelno, record.levelname),
            "msg": record.getMessage(),
            "service": service_name(),
        }
        if record.name != _logger.name:
            line["logger"] = record.name
        line |= getattr(record, "fields", {})
        if record.exc_info and record.exc_info[1]:
            line["error"] = describe(record.exc_info[1])
            line["stack"] = "".join(traceback.format_tb(record.exc_info[2]))
        span = trace.get_current_span().get_span_context()
        if span.is_valid:
            line |= {"trace_id": trace.format_trace_id(span.trace_id), "span_id": trace.format_span_id(span.span_id)}
        return json.dumps(line, ensure_ascii=False)


def setup(stream: TextIO) -> None:
    handler = logging.StreamHandler(stream)
    handler.setFormatter(_JsonFormatter())
    logging.basicConfig(level=logging.WARNING, handlers=[handler], force=True)
    logging.captureWarnings(True)
    _logger.setLevel(logging.INFO)


def info(msg: str, **fields: object) -> None:
    _logger.info(msg, extra={"fields": fields})


def warn(msg: str, **fields: object) -> None:
    _logger.warning(msg, extra={"fields": fields})


def error(msg: str, **fields: object) -> None:
    _logger.error(msg, extra={"fields": fields})


def exception(msg: str) -> None:
    """처리 중인 예외의 종류, 문구, 위치를 함께 남긴다."""
    _logger.exception(msg)
