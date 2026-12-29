import locust  # noqa: F401 - 표준 라이브러리를 먼저 바꾼다.

import io
import json
import time
import unittest

import gevent
from gevent.event import Event

from loadgenerator import log, run
from loadgenerator.browser import route
from loadgenerator.config import Config

from .fake_shop import FakeShop


class RouteTest(unittest.TestCase):
    def test_ids_and_queries_are_grouped(self):
        for path, name in (
            ("/products", "/products"), ("/products?q=a&page=2", "/products"), ("/products/mug", "/products/{id}"),
            ("/cart/items/%ED%95%9C", "/cart/items/{id}"), ("/cart/items", "/cart/items"), ("/orders/1-2?x", "/orders/{id}"),
            ("/login?next=%2Fcheckout", "/login"), ("/unknown/a@b", "기타"),
        ):
            self.assertEqual(route(path), name)


class RunTest(unittest.TestCase):
    def setUp(self):
        self.shop = FakeShop().start()
        self.addCleanup(self.shop.close)
        self.logs = io.StringIO()
        log.setup(self.logs)

    def shopping(self, seconds=2.0, users=6, members=3, stopping=None):
        config = Config(self.shop.url, users, members, seconds, "run1")
        return run.run(config, stopping or Event(), "test", pause=(0.001, 0.01))

    def assertClean(self):
        self.assertEqual(self.shop.violations, [])
        self.assertEqual(self.shop.state()["carts"], 0, "장바구니가 남음")
        for line in self.logs.getvalue().splitlines():
            json.loads(line)
        for secret in self.shop.secrets | {"@test.invalid"}:
            self.assertNotIn(secret, self.logs.getvalue())

    def reasons(self, result):
        return {(r["route"], r["reason"]) for r in result["reasons"]}

    def test_whole_flow(self):
        result = self.shopping(seconds=4)
        self.assertClean()
        self.assertEqual((result["failures"], result["crashes"], result["reasons"]), (0, 0, []), self.logs.getvalue())
        self.assertEqual(run.exit_code(result), 0)
        state = self.shop.state()
        self.assertEqual(result["requests"], state["requests"])
        self.assertTrue(progress_end := result["shopping"]["requests"])
        self.assertLess(progress_end, result["requests"])  # 장바구니를 비우는 요청은 빠진다.
        progress = [r for r in map(json.loads, self.logs.getvalue().splitlines()) if r["msg"] == "가상 트래픽 진행"]
        self.assertIn(len(progress), (1, 2))  # 2초마다. 마지막 것은 끝나는 때와 겹칠 수 있다.
        self.assertEqual((progress[0]["users"], progress[0]["failures"]), (6, 0))
        self.assertTrue(0 < progress[0]["requests"] < result["requests"])
        self.assertAlmostEqual(progress[0]["rps"], progress[0]["requests"] / progress[0]["seconds"], delta=progress[0]["rps"] * 0.05)
        self.assertEqual(result["orders"], state["orders"])
        self.assertEqual({(r["method"], r["route"]): r["requests"] for r in result["routes"]}, dict(self.shop.requests))
        self.assertEqual(set(self.shop.requests), {
            ("GET", "/products"), ("GET", "/products/{id}"), ("GET", "/cart"), ("POST", "/cart/items"), ("POST", "/cart/items/{id}"),
            ("GET", "/signup"), ("POST", "/signup"), ("GET", "/login"), ("POST", "/login"), ("POST", "/logout"),
            ("GET", "/checkout"), ("POST", "/orders"), ("GET", "/orders"), ("GET", "/orders/{id}"),
        })
        # 회원은 한 번만 가입하고, 이메일로 이번 실행을 찾을 수 있다.
        self.assertEqual(set(self.shop.passwords), {f"load-run1-{n}@test.invalid" for n in (1, 2, 3)})
        self.assertEqual((result["sign_ups"], self.shop.requests["POST", "/signup"]), (3, 3))
        self.assertEqual(len(set(self.shop.passwords.values())), 3)
        self.assertGreater(state["filled"], 3, "비회원이 담지 않음")
        self.assertTrue(0 <= result["p50_ms"] <= result["p95_ms"] <= result["p99_ms"])

    def test_only_members_or_only_guests(self):
        self.assertGreater(self.shopping(users=2, members=2)["orders"], 0)
        guests = self.shopping(users=2, members=0)
        self.assertEqual((guests["orders"], guests["sign_ups"], guests["failures"]), (0, 0, 0))
        self.assertClean()

    def test_unreachable_shop_fails(self):
        self.shop.close()
        result = self.shopping(seconds=1)
        self.assertGreater(result["requests"], 0)
        self.assertEqual((result["failure_rate"], run.exit_code(result)), (1.0, 1))
        self.assertClean()

    def test_errors_are_counted_and_logged_with_request_id(self):
        self.shop.fault = lambda method, path, count: 503 if path == "/products/{id}" and count % 3 == 0 else None
        result = self.shopping()
        self.assertClean()
        self.assertEqual(result["failures"], self.shop.statuses[503])
        self.assertEqual(self.reasons(result), {("/products/{id}", "상태 코드 503")})
        self.assertEqual(run.exit_code(result), 1)
        warnings = [r for r in map(json.loads, self.logs.getvalue().splitlines()) if r["level"] == "WARN"]
        self.assertEqual(len(warnings), 5)
        self.assertRegex(warnings[0]["request_id"], r"^[0-9a-f]{32}$")

    def test_wrong_page_is_a_failure(self):
        self.shop.fault = lambda method, path, count: 200 if path == "/products/{id}" else None
        self.assertEqual(self.reasons(self.shopping(seconds=1)), {("/products/{id}", "담기 폼이 없음")})

    def test_expected_answers_are_not_failures(self):
        with self.subTest("가격이 바뀐 주문은 새 합계로 다시 보냄"):
            self.shop.price_changes = 3
            result = self.shopping()
            self.assertEqual((result["failures"], self.shop.price_changes, self.shop.statuses[409]), (0, 0, 3))
            self.assertEqual(result["orders"], self.shop.state()["orders"])
        with self.subTest("더 담을 수 없음"):
            self.shop.full = True
            before = self.shop.statuses[409]
            self.assertEqual(self.shopping(seconds=1, members=0)["failures"], 0)
            self.assertGreater(self.shop.statuses[409], before)
        self.assertClean()

    def test_ordering_an_already_empty_cart(self):
        def fault(method, path, count):
            if (method, path) == ("POST", "/orders"):  # 다른 탭에서 먼저 비웠다.
                for cart in self.shop.carts.values():
                    cart.clear()

        self.shop.fault = fault
        result = self.shopping(users=1, members=1)
        self.assertGreater(self.shop.requests["POST", "/orders"], 0)
        self.assertEqual((result["failures"], result["orders"]), (0, 0))

    def test_sign_up_limit_makes_a_guest(self):
        self.shop.fault = lambda method, path, count: 429 if (method, path) == ("POST", "/signup") else None
        result = self.shopping(users=2, members=2)
        self.assertEqual((result["failures"], result["sign_ups"], result["orders"]), (0, 0, 0))
        self.assertEqual(self.shop.requests["POST", "/signup"], 2)
        self.assertGreater(self.shop.requests["POST", "/cart/items"], 0)
        self.assertIn("제한에 걸려", self.logs.getvalue())
        self.assertClean()

    def test_lost_answers(self):
        """처리됐지만 답을 받지 못한 가입은 로그인으로, 주문은 같은 키로 이어간다."""
        lost = {("POST", "/signup"), ("POST", "/orders")}
        self.shop.fault = lambda method, path, count: "drop" if (method, path) in lost and count == 1 else None
        result = self.shopping(users=1, members=1, seconds=3)
        self.assertEqual(result["failures"], 2)
        self.assertEqual({r["reason"].partition(":")[0] for r in result["reasons"]}, {"응답을 받지 못함"})
        self.assertGreater(result["orders"], 0)
        self.assertEqual(result["orders"], self.shop.state()["orders"], "같은 주문이 두 번 접수됨")
        self.assertEqual(len(self.shop.passwords), 1)
        self.assertClean()

    def test_stop_before_start(self):
        stopping = Event()
        stopping.set()
        result = self.shopping(stopping=stopping)
        self.assertEqual((result["requests"], run.exit_code(result)), (0, 1))

    def test_stop_while_users_are_still_arriving(self):
        stopping = Event()
        gevent.spawn_later(1.5, stopping.set)
        began = time.monotonic()
        result = self.shopping(seconds=100, users=30, stopping=stopping)
        self.assertLess(time.monotonic() - began, 4)
        self.assertGreater(result["requests"], 0)
        self.assertClean()

    def test_exit_code(self):
        def code(requests, failures, crashes=0):
            return run.exit_code({"requests": requests, "failures": failures, "crashes": crashes})

        self.assertEqual([code(100, 0), code(100, 1), code(1000, 10)], [0, 0, 0])
        self.assertEqual([code(0, 0), code(1000, 11), code(100, 0, crashes=1)], [1, 1, 1])
