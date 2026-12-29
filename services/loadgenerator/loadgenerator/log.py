"""한 줄 JSON 로그. 라이브러리의 로그도 같은 모양으로 남긴다."""

import datetime
import json
import logging
import os
import traceback
from typing import TextIO

_LEVELS = {logging.WARNING: "WARN", logging.CRITICAL: "ERROR"}
_logger = logging.getLogger("loadgenerator")


class _JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        time = datetime.datetime.fromtimestamp(record.created, datetime.UTC)
        line = {
            "time": time.isoformat(timespec="milliseconds").replace("+00:00", "Z"),
            "level": _LEVELS.get(record.levelno, record.levelname),
            "msg": record.getMessage(),
            "service": os.environ.get("OTEL_SERVICE_NAME") or "loadgenerator",
        }
        if record.name != _logger.name:
            line["logger"] = record.name
        line |= getattr(record, "fields", {})
        if record.exc_info and record.exc_info[0]:
            # 예외의 문구에는 보낸 값이 섞일 수 있으므로 종류와 위치만 남긴다.
            line["error"] = record.exc_info[0].__name__
            line["stack"] = "".join(traceback.format_tb(record.exc_info[2]))
        return json.dumps(line, ensure_ascii=False)


def setup(stream: TextIO) -> None:
    handler = logging.StreamHandler(stream)
    handler.setFormatter(_JsonFormatter())
    logging.basicConfig(level=logging.WARNING, handlers=[handler], force=True)
    logging.captureWarnings(True)
    # Locust가 부르는 모듈의 사용 중단 예고는 실행 결과와 관계가 없다. Locust가 경고 필터를 바꾸므로 여기서 거른다.
    logging.getLogger("py.warnings").setLevel(logging.ERROR)
    _logger.setLevel(logging.INFO)


def info(msg: str, **fields: object) -> None:
    _logger.info(msg, extra={"fields": fields})


def warn(msg: str, **fields: object) -> None:
    _logger.warning(msg, extra={"fields": fields})


def error(msg: str, **fields: object) -> None:
    _logger.error(msg, extra={"fields": fields})


def exception(msg: str) -> None:
    """처리 중인 예외의 종류와 위치를 함께 남긴다."""
    _logger.exception(msg)
