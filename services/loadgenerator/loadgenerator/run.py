"""Locust로 가상 사용자를 실행하고 결과를 모은다."""

import itertools
import random
import time

import gevent
from gevent.event import Event
from locust import FastHttpUser, task
from locust.env import Environment
from locust.exception import StopUser

from . import log
from .browser import Browser, RequestFailed
from .config import Config
from .session import Session, Stopped
from .shopper import Member, Shopper

# 끝낼 때 진행 중인 요청과 장바구니 비우기를 기다리는 시간. SIGTERM부터 10초 안에 끝나야 한다.
_CLEANUP_SECONDS = 7.5
_MAX_FAILURE_RATE = 0.01
_MAX_REASONS = 20
_PROGRESS_SECONDS = 2


def run(config: Config, stopping: Event, version: str = "dev", pause: tuple[float, float] = (1, 3)) -> dict:
    """정해진 시간이 지나거나 stopping이 켜질 때까지 쇼핑한 결과를 돌려준다."""
    session = Session(config, pause, stopping)
    numbers = itertools.count(1)

    class _User(FastHttpUser):
        abstract = True
        host = config.target_url
        insecure = False
        connection_timeout = 3
        network_timeout = 7  # frontend가 가장 오래 기다리는 주문이 6초다.

        def shopper(self, browser: Browser) -> Shopper:
            return Shopper(browser, session, random.Random())

        @task
        def shop(self) -> None:
            if stopping.is_set():
                raise StopUser
            session.shopping += 1
            _shop(self.shopper(Browser(self.client, config.target_url, version, session.reported)), session)
            session.shopping -= 1
            raise StopUser

    class _Guest(_User):
        pass

    class _Member(_User):
        fixed_count = config.members

        def shopper(self, browser: Browser) -> Shopper:
            return Member(browser, session, random.Random(), next(numbers))

    classes = ([_Member] if config.members else []) + ([_Guest] if config.users > config.members else [])
    environment = Environment(user_classes=classes, host=config.target_url)
    runner = environment.create_local_runner()
    began = time.monotonic()
    shopping = {}
    if not stopping.is_set():
        # 한꺼번에 가입하지 않게 전체 시간의 10%, 최대 30초에 나눠 들어온다.
        runner.start(config.users, spawn_rate=max(1, config.users / max(1, min(30, config.duration_seconds / 10))))
        _watch(environment.stats, runner, session, stopping, began)
        shopping = _numbers(environment.stats.total)
        stopping.set()
        deadline = time.monotonic() + _CLEANUP_SECONDS
        while session.shopping and time.monotonic() < deadline:
            gevent.sleep(0.05)
    unfinished = session.shopping + session.uncleaned
    runner.quit()
    if unfinished:
        log.warn("장바구니를 비우지 못한 사용자가 있음", users=unfinished)
    # 모두가 한꺼번에 장바구니를 비우는 동안은 느려지므로, 그 전까지의 수치를 따로 남긴다.
    return _result(environment.stats, session, time.monotonic() - began) | {"shopping": shopping}


def _watch(stats, runner, session: Session, stopping: Event, began: float) -> None:
    """끝날 때까지 기다리며 진행 상황을 남긴다. 부하 테스트 페이지가 읽는다."""
    before, at = 0, began
    end = began + session.config.duration_seconds
    while (left := end - time.monotonic()) > 0 and not stopping.wait(min(left, _PROGRESS_SECONDS)):
        total = stats.total  # 시작할 때 새로 만들어지므로 매번 다시 찾는다.
        now, requests = time.monotonic(), total.num_requests
        if now - at < _PROGRESS_SECONDS / 2:
            continue  # 마지막 자투리는 짧아서 초당 요청 수가 튄다.
        log.info(
            "가상 트래픽 진행", seconds=round(now - began, 1), users=runner.user_count, requests=requests,
            failures=total.num_failures, rps=round((requests - before) / (now - at), 1),
            p95_ms=round(total.get_current_response_time_percentile(0.95) or 0),  # 최근 약 10초
            orders=session.orders,
        )
        before, at = requests, now


def _shop(shopper: Shopper, session: Session) -> None:
    try:
        while True:
            try:
                shopper.visit()
            except RequestFailed:
                pass  # 통계에 남았다. 처음부터 다시 둘러본다.
            except Stopped:
                raise
            except Exception:
                _crashed(session)
            session.pause()
    except Stopped:
        pass
    for _ in range(2):
        try:
            shopper.empty_cart()
            return
        except RequestFailed:
            continue
        except Exception:
            _crashed(session)
            break
    session.uncleaned += 1


def _crashed(session: Session) -> None:
    session.crashes += 1
    if session.crashes <= 5:
        log.exception("가상 사용자의 내부 오류")


def _numbers(entry) -> dict:
    return {
        "requests": entry.num_requests,
        "failures": entry.num_failures,
        "failure_rate": round(entry.fail_ratio, 4),
        "p50_ms": round(entry.get_response_time_percentile(0.5) or 0),
        "p95_ms": round(entry.get_response_time_percentile(0.95) or 0),
        "p99_ms": round(entry.get_response_time_percentile(0.99) or 0),
    }


def _result(stats, session: Session, seconds: float) -> dict:
    entries = sorted(stats.entries.values(), key=lambda e: (e.name, e.method))
    reasons = [
        {"method": method, "route": name, "reason": reason, "count": count}
        for (method, name, reason), count in session.reported.most_common(_MAX_REASONS)
    ]
    return {
        "run_id": session.config.run_id,
        "seconds": round(seconds, 1),
        **_numbers(stats.total),
        "orders": session.orders,
        "sign_ups": session.sign_ups,
        "crashes": session.crashes,
        "routes": [{"method": e.method, "route": e.name, **_numbers(e)} for e in entries],
        "reasons": reasons,
    }


def exit_code(result: dict) -> int:
    failed = not result["requests"] or result["failures"] / result["requests"] > _MAX_FAILURE_RATE or result["crashes"]
    return 1 if failed else 0
