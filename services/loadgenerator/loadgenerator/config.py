"""환경 변수로 받는 설정."""

import re
import secrets
import string
from collections.abc import Mapping
from dataclasses import dataclass
from urllib.parse import urlsplit


@dataclass(frozen=True)
class Config:
    target_url: str
    users: int
    members: int  # users 가운데 가입해 주문하는 사용자
    duration_seconds: float
    run_id: str


def _integer(env: Mapping[str, str], name: str, default: int, least: int, most: int) -> int:
    raw = env.get(name) or str(default)
    if not (raw.isascii() and raw.isdigit() and len(raw) < 10 and least <= int(raw) <= most):
        raise ValueError(f"{name}은(는) {least}에서 {most} 사이의 정수여야 합니다")
    return int(raw)


def _target(raw: str) -> str:
    try:
        url = urlsplit(raw)
        url.port  # noqa: B018 - 잘못된 포트면 ValueError
        valid = url.scheme in ("http", "https") and url.hostname and url.path in ("", "/")
        valid = valid and not (url.query or url.fragment or "@" in url.netloc)
    except ValueError:
        valid = False
    if not valid:
        raise ValueError("TARGET_URL은 http://frontend:8080처럼 경로와 계정이 없는 주소여야 합니다")
    return f"{url.scheme}://{url.netloc}"


def load(env: Mapping[str, str]) -> Config:
    users = _integer(env, "LOAD_USERS", 10, 1, 100)
    members = _integer(env, "LOAD_MEMBERS", min(3, users), 0, 10)
    if members > users:
        raise ValueError("LOAD_MEMBERS는 LOAD_USERS보다 클 수 없습니다")
    letters = string.ascii_lowercase + string.digits
    run_id = env.get("LOAD_RUN_ID") or "".join(secrets.choice(letters) for _ in range(8))
    if not re.fullmatch(r"[a-z0-9]{1,16}", run_id):
        raise ValueError("LOAD_RUN_ID는 영문 소문자와 숫자 1~16자여야 합니다")
    return Config(
        target_url=_target(env.get("TARGET_URL") or "http://frontend:8080"),
        users=users,
        members=members,
        duration_seconds=_integer(env, "LOAD_DURATION_SECONDS", 300, 10, 3600),
        run_id=run_id,
    )
