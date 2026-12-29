"""한 번의 실행에서 모든 가상 사용자가 함께 쓰는 상태."""

import random
from collections import Counter

from gevent.event import Event

from .config import Config


class Stopped(Exception):
    """쇼핑을 끝낼 때가 됐다."""


class Session:
    def __init__(self, config: Config, pause: tuple[float, float], stopping: Event):
        self.config, self.stopping = config, stopping
        self._pause = pause
        self.shopping = 0  # 아직 끝나지 않은 사용자
        self.uncleaned = 0  # 장바구니를 비우지 못한 사용자
        self.sign_ups = 0
        self.orders = 0
        self.crashes = 0
        self.reported: Counter = Counter()

    def pause(self) -> None:
        """다음 행동까지 쉰다. 끝낼 때가 되면 바로 Stopped를 낸다."""
        if self.stopping.wait(random.uniform(*self._pause)):
            raise Stopped
