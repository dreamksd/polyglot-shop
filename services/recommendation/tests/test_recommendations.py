import asyncio

from grpc import StatusCode

from .helpers import ServiceTestCase, product


class Recommendations(ServiceTestCase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.kitchen = {f"k{n}" for n in range(6)}
        self.fashion = {f"f{n}" for n in range(6)}
        self.stationery = {f"s{n}" for n in range(6)}
        self.catalog.products = [
            product(id, category)
            for ids, category in ((self.kitchen, "주방"), (self.fashion, "패션"), (self.stationery, "문구"))
            for id in ids
        ]
        await self.start()

    async def test_같은_분류가_먼저_나오고_요청한_상품은_빠진다(self):
        got = await self.recommend_ids("k0", limit=12)
        self.assertEqual(set(got[:5]), self.kitchen - {"k0"})
        self.assertEqual(len(set(got)), 12)
        self.assertLessEqual(set(got[5:]), self.fashion | self.stationery)

    async def test_여러_분류를_담았으면_그_분류들이_먼저다(self):
        got = await self.recommend_ids("k0", "f0", "k0", limit=12)
        self.assertEqual(set(got[:10]), (self.kitchen | self.fashion) - {"k0", "f0"})
        self.assertLessEqual(set(got[10:]), self.stationery)

    async def test_개수(self):
        for limit, count in ((0, 4), (1, 1), (4, 4), (12, 12)):
            with self.subTest(limit=limit):
                self.assertEqual(len(await self.recommend_ids(limit=limit)), count)

    async def test_상품이_모자라면_있는_만큼_준다(self):
        self.catalog.products = [product("a"), product("b"), product("c")]
        self.assertEqual(set(await self.recommend_ids("a", limit=12)), {"b", "c"})

    async def test_전부_담았거나_상품이_없으면_빈_목록이다(self):
        self.assertEqual(await self.recommend(*self.kitchen, *self.fashion, *self.stationery), [])
        self.catalog.products = []
        self.assertEqual(await self.recommend(), [])

    async def test_모르는_상품은_무시한다(self):
        got = await self.recommend_ids("없는-상품", "k0", limit=5)
        self.assertEqual(set(got), self.kitchen - {"k0"})
        self.assertEqual(len(await self.recommend_ids("없는-상품")), 4)

    async def test_100개가_넘는_상품도_모두_후보다(self):
        self.catalog.products = [product(f"p{n:03}", "주방" if n in (0, 249) else "패션") for n in range(250)]
        self.assertEqual((await self.recommend_ids("p000"))[0], "p249")
        self.assertEqual([c[:2] for c in self.catalog.calls], [(100, 0), (100, 100), (100, 200)])
        excluded = [f"p{n:03}" for n in range(100)]
        self.assertTrue(all(id >= "p100" for id in await self.recommend_ids(*excluded, limit=12)))

    async def test_다섯_쪽까지만_조회한다(self):
        self.catalog.products = [product(f"p{n:03}", "주방" if n in (0, 499, 500) else "패션") for n in range(501)]
        got = await self.recommend_ids("p000", limit=12)
        self.assertEqual(got[0], "p499")
        self.assertNotIn("p500", got)
        self.assertEqual(len(self.catalog.calls), 5)

    async def test_쪽을_넘기는_사이_상품이_늘어도_겹치지_않는다(self):
        self.catalog.products = [product(f"p{n:03}", "주방" if n in (99, 100) else "패션") for n in range(101)]

        def insert(offset):
            if offset == 0:
                self.catalog.products.append(product("a", "패션"))

        self.catalog.on_page = insert
        got = await self.recommend_ids("p100", limit=12)
        self.assertEqual(got[0], "p099")
        self.assertEqual(len(set(got)), 12)

    async def test_이름과_가격은_조회한_그대로이고_캐시하지_않는다(self):
        self.catalog.products = [product("a", price=1000)]
        self.assertEqual(await self.recommend(), self.catalog.products)
        self.catalog.products = [product("a", price=2000)]
        self.assertEqual((await self.recommend())[0].price_krw, 2000)

    async def test_순서는_무작위이고_난수를_고정하면_같다(self):
        first = [await self.recommend_ids("k0", limit=12) for _ in range(5)]
        self.assertGreater(len({tuple(ids[:5]) for ids in first}), 1)
        self.assertGreater(len({tuple(ids[5:]) for ids in first}), 1)
        await self.start(seed=1)
        self.assertEqual([await self.recommend_ids("k0", limit=12) for _ in range(5)], first)

    async def test_형식이_틀리면_상품_서비스를_부르지_않고_거절한다(self):
        bad = {
            "101개": (["a"] * 101, 0),
            "빈 ID": (["a", ""], 0),
            "101바이트": (["a" * 101], 0),
            "한글 102바이트": (["가" * 34], 0),
            "개수 -1": ([], -1),
            "개수 13": ([], 13),
        }
        for name, (ids, limit) in bad.items():
            with self.subTest(name):
                await self.assert_fails(StatusCode.INVALID_ARGUMENT, self.recommend(*ids, limit=limit))
        self.assertEqual(self.catalog.calls, [])
        # 경계값은 받는다.
        await self.recommend(*(f"{n:03}" + "a" * 97 for n in range(100)), limit=12)

    async def test_동시_요청(self):
        results = await asyncio.gather(*(self.recommend_ids(f"k{n % 6}", limit=5) for n in range(60)))
        for n, got in enumerate(results):
            self.assertEqual(set(got), self.kitchen - {f"k{n % 6}"})
