using Grpc.Core;
using Shop.Cart.V1;
using static PolyglotShop.Carts.Tests.Instance;

namespace PolyglotShop.Carts.Tests;

public sealed class SharedInstance : IAsyncLifetime
{
    public Instance Value { get; private set; } = null!;
    public async ValueTask InitializeAsync() => Value = await Start();
    public ValueTask DisposeAsync() => Value.DisposeAsync();
}

public sealed class CartTests(SharedInstance shared) : IClassFixture<SharedInstance>
{
    private readonly Instance cart = shared.Value;

    /// <summary>같은 시험을 회원과 비회원 장바구니에 모두 한다.</summary>
    public static TheoryData<string> Kinds => ["user", "guest"];
    private static Owner New(string kind) => kind == "user" ? User() : Guest();

    private async Task Fill(Owner owner, int from, int count, int quantity = 1)
    {
        for (var i = from; i < from + count; i++) await cart.Add(owner, $"p{i}", quantity);
    }

    [Theory, MemberData(nameof(Kinds))]
    public async Task 담고_바꾸고_뺀다(string kind)
    {
        var owner = New(kind);
        Assert.Equal("", await cart.Get(owner));
        Assert.Equal("z:2", await cart.Add(owner, "z", 2));
        Assert.Equal("z:2 a:1", await cart.Add(owner, "a"));
        Assert.Equal("z:5 a:1", await cart.Add(owner, "z", 3));
        Assert.Equal("z:5 a:1 m:99", await cart.Add(owner, "m", 99));
        Assert.Equal("z:99 a:1 m:99", await cart.Set(owner, "z", 99));
        Assert.Equal("z:1 a:1 m:99", await cart.Set(owner, "z", 1));
        Assert.Equal("z:1 m:99", await cart.Set(owner, "a", 0));
        // 뺐다가 다시 담으면 맨 뒤로 간다.
        Assert.Equal("z:1 m:99 a:4", await cart.Add(owner, "a", 4));
        Assert.Equal("z:1 m:99 a:4", await cart.Get(owner));
    }

    [Theory, MemberData(nameof(Kinds))]
    public async Task 담겨_있지_않은_상품은_바꿀_수_없고_빼는_것은_된다(string kind)
    {
        var owner = New(kind);
        await Fails(StatusCode.NotFound, () => cart.Set(owner, "a", 1));
        Assert.Equal("", await cart.Set(owner, "a", 0));
        await cart.Add(owner, "a");
        await Fails(StatusCode.NotFound, () => cart.Set(owner, "b", 1));
        Assert.Equal("a:1", await cart.Set(owner, "b", 0));
        Assert.Equal("", await cart.Set(owner, "a", 0));
        Assert.Equal("", await cart.Get(owner));
    }

    [Theory, MemberData(nameof(Kinds))]
    public async Task 한도를_넘으면_그대로_둔다(string kind)
    {
        var owner = New(kind);
        await cart.Add(owner, "p0", 98);
        await Fails(StatusCode.FailedPrecondition, () => cart.Add(owner, "p0", 2));
        Assert.Equal("p0:98", await cart.Get(owner));
        Assert.Equal("p0:99", await cart.Add(owner, "p0"));
        await Fill(owner, 1, 49);
        var full = await cart.Get(owner);
        Assert.Equal(50, full.Split(' ').Length);
        await Fails(StatusCode.FailedPrecondition, () => cart.Add(owner, "p50"));
        Assert.Equal(full, await cart.Get(owner));
        // 이미 담은 상품은 더 담을 수 있다.
        Assert.Contains("p49:2", await cart.Add(owner, "p49"));
    }

    [Fact]
    public async Task 형식이_틀린_요청은_거절한다()
    {
        var user = User();
        var uuid = user.UserId;
        var token = Guest().GuestToken;
        async Task Invalid(Func<Task> call) => await Fails(StatusCode.InvalidArgument, call);

        foreach (var quantity in new[] { 0, -1, 100, int.MinValue, int.MaxValue }) await Invalid(() => cart.Add(user, "a", quantity));
        foreach (var quantity in new[] { -1, 100 }) await Invalid(() => cart.Set(user, "a", quantity));
        string[] products = ["", new('a', 101), new('가', 34), "a b", "a\n", "\u00a0a", "a\u3000", "a\0", "a\u0085", "\u007f"];
        foreach (var product in products)
        {
            await Invalid(() => cart.Add(user, product));
            await Invalid(() => cart.Set(user, product, 0));
            await Invalid(() => cart.RemoveOrdered(user, Uuid(), (product, 1)));
        }
        await Invalid(async () => await cart.Client.AddItemAsync(new() { Owner = user }));

        string[] uuids = ["", "1", uuid[1..], uuid + "0", uuid.Replace("-", ""), $"{{{uuid}}}", uuid + "\n", " " + uuid, "g" + uuid[1..], "+" + uuid[1..], "0x" + uuid[2..]];
        foreach (var bad in uuids)
        {
            await Invalid(() => cart.Get(new() { UserId = bad }));
            await Invalid(() => cart.Merge(new() { GuestToken = token }, new() { UserId = bad }));
            await Invalid(() => cart.RemoveOrdered(new() { UserId = bad }, uuid, ("a", 1)));
            await Invalid(() => cart.RemoveOrdered(user, bad, ("a", 1)));
        }
        string[] tokens = ["", token[1..], token + "A", token[1..] + "=", token[1..] + "+", token[1..] + "/", token + "\n", token[1..] + "가"];
        foreach (var bad in tokens)
        {
            var owner = new Owner { GuestToken = bad };
            await Invalid(() => cart.Get(owner));
            await Invalid(() => cart.Add(owner, "a"));
            await Invalid(() => cart.Set(owner, "a", 1));
            await Invalid(() => cart.Merge(owner, user));
        }
        foreach (var none in new[] { null, new Owner() })
        {
            await Invalid(async () => await cart.Client.GetCartAsync(new() { Owner = none }));
            await Invalid(async () => await cart.Client.AddItemAsync(new() { Owner = none, Item = new() { ProductId = "a", Quantity = 1 } }));
            await Invalid(async () => await cart.Client.SetItemQuantityAsync(new() { Owner = none, ProductId = "a", Quantity = 1 }));
        }
        await Invalid(() => cart.RemoveOrdered(user, Uuid()));
        await Invalid(() => cart.RemoveOrdered(user, Uuid(), [.. Enumerable.Range(0, 51).Select(i => ($"p{i}", 1))]));
        foreach (var quantity in new[] { 0, -1, 100 }) await Invalid(() => cart.RemoveOrdered(user, Uuid(), ("a", 1), ("b", quantity)));
        Assert.Equal("", await cart.Get(user));
    }

    [Fact]
    public async Task 허용하는_상품_ID는_그대로_보관한다()
    {
        var user = User();
        string[] ids = [new('a', 100), new string('가', 33) + "a", "1", "1.0", "-5", "nan", "'\"\\{}%_:*", "🛒"];
        foreach (var id in ids) await cart.Add(user, id);
        Assert.Equal(string.Join(' ', ids.Select(i => i + ":1")), await cart.Get(user));
    }

    [Fact]
    public async Task UUID의_대소문자는_구분하지_않는다()
    {
        var user = User();
        await cart.Add(user, "a", 3);
        var upper = new Owner { UserId = user.UserId.ToUpperInvariant() };
        Assert.Equal("a:3", await cart.Get(upper));
        var order = Uuid();
        await cart.RemoveOrdered(user, order, ("a", 1));
        await cart.RemoveOrdered(upper, order.ToUpperInvariant(), ("a", 1));
        Assert.Equal("a:2", await cart.Get(user));
    }

    [Fact]
    public async Task 비회원_장바구니를_한_번만_합친다()
    {
        var (guest, user) = (Guest(), User());
        await cart.Add(user, "b", 2);
        await cart.Add(user, "a", 60);
        await cart.Add(guest, "c", 5);
        await cart.Add(guest, "a", 60);
        await cart.Add(guest, "b", 1);
        const string merged = "b:3 a:99 c:5";
        Assert.Equal(merged, await cart.Merge(guest, user));
        Assert.Equal(merged, await cart.Merge(guest, user));
        Assert.Equal(merged, await cart.Get(user));
        Assert.Equal("", await cart.Get(guest));
        Assert.False(await (await Redis()).KeyExistsAsync(Key(guest)));
    }

    [Fact]
    public async Task 빈_장바구니끼리도_합친다()
    {
        var (guest, user) = (Guest(), User());
        Assert.Equal("", await cart.Merge(guest, user));
        await cart.Add(guest, "a");
        await cart.Add(guest, "b", 99);
        Assert.Equal("a:1 b:99", await cart.Merge(guest, user));
    }

    [Fact]
    public async Task 합칠_때_50종류를_넘는_상품은_버린다()
    {
        var (guest, user) = (Guest(), User());
        await Fill(user, 0, 48);
        await Fill(guest, 46, 6); // 46, 47은 이미 있고 48, 49만 들어갈 자리가 있다.
        await cart.Add(guest, "p0", 7);
        var expected = Enumerable.Range(0, 50).Select(i => $"p{i}:{i switch { 0 => 8, 46 or 47 => 2, _ => 1 }}");
        Assert.Equal(string.Join(' ', expected), await cart.Merge(guest, user));
        Assert.Equal("", await cart.Get(guest));
    }

    [Fact]
    public async Task 동시에_합쳐도_한_번만_더한다()
    {
        var (guest, user) = (Guest(), User());
        await cart.Add(guest, "a", 3);
        await Task.WhenAll(Enumerable.Range(0, 20).Select(_ => cart.Merge(guest, user)));
        Assert.Equal("a:3", await cart.Get(user));
    }

    [Fact]
    public async Task 주문한_만큼만_뺀다()
    {
        var user = User();
        var order = Uuid();
        await cart.Add(user, "a", 3);
        await cart.Add(user, "b", 2);
        await cart.Add(user, "gone", 1);
        await cart.Set(user, "gone", 0);
        await cart.Add(user, "less", 1);
        await cart.Add(user, "new", 4); // 주문하는 사이 담았다.
        var items = new[] { ("a", 2), ("b", 2), ("gone", 1), ("less", 5) };
        await cart.RemoveOrdered(user, order, items);
        Assert.Equal("a:1 new:4", await cart.Get(user));
        await cart.Add(user, "b", 2);
        await cart.RemoveOrdered(user, order, items);
        Assert.Equal("a:1 new:4 b:2", await cart.Get(user));
        // 다른 주문은 따로 센다.
        await cart.RemoveOrdered(user, Uuid(), ("b", 1));
        Assert.Equal("a:1 new:4 b:1", await cart.Get(user));
    }

    [Fact]
    public async Task 같은_주문을_동시에_보내도_한_번만_뺀다()
    {
        var user = User();
        var order = Uuid();
        await cart.Add(user, "a", 50);
        await Task.WhenAll(Enumerable.Range(0, 20).Select(_ => cart.RemoveOrdered(user, order, ("a", 3))));
        Assert.Equal("a:47", await cart.Get(user));
    }

    [Fact]
    public async Task 처리한_주문을_48시간_기억한다()
    {
        var user = User();
        var (recent, old) = (Uuid(), Uuid());
        await cart.Add(user, "a", 50);
        var redis = await Redis();
        var key = $"cart:orders:{user.UserId}";
        var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        await redis.SortedSetAddAsync(key, recent, now - (48 * 3600) + 60);
        await redis.SortedSetAddAsync(key, old, now - (48 * 3600) - 60);
        await cart.RemoveOrdered(user, recent, ("a", 1));
        Assert.Equal("a:50", await cart.Get(user));
        // 48시간이 지난 기록은 다음 주문 때 지워진다.
        Assert.Null(await redis.SortedSetScoreAsync(key, old));
        // 만료 시간이 있으면 메모리가 찼을 때 비회원 장바구니보다 먼저 지워져 두 번 뺄 수 있다.
        Assert.Null(await redis.KeyTimeToLiveAsync(key));
    }

    [Theory, MemberData(nameof(Kinds))]
    public async Task 동시에_50번_담으면_정확히_50개다(string kind)
    {
        var owner = New(kind);
        await Task.WhenAll(Enumerable.Range(0, 50).Select(_ => cart.Add(owner, "a")));
        Assert.Equal("a:50", await cart.Get(owner));
    }

    [Fact]
    public async Task 비회원_장바구니만_마지막으로_바꾼_뒤_7일에_만료된다()
    {
        var (guest, user) = (Guest(), User());
        var redis = await Redis();
        var week = TimeSpan.FromDays(7);
        async Task<TimeSpan> Ttl() => (await redis.KeyTimeToLiveAsync(Key(guest)))!.Value;
        async Task Shorten() => await redis.KeyExpireAsync(Key(guest), TimeSpan.FromHours(1));
        async Task Renewed()
        {
            Assert.InRange(await Ttl(), week - TimeSpan.FromMinutes(1), week);
            await Shorten();
        }

        await cart.Add(guest, "a", 98);
        await Renewed();
        await cart.Add(guest, "a");
        await Renewed();
        await cart.Set(guest, "a", 5);
        await Renewed();
        await cart.Add(guest, "b");
        await Renewed();
        await cart.Set(guest, "b", 0);
        await Renewed();
        // 조회와 바꾸지 못한 요청은 늘리지 않는다.
        await cart.Get(guest);
        await Fails(StatusCode.FailedPrecondition, () => cart.Add(guest, "a", 99));
        await Fails(StatusCode.NotFound, () => cart.Set(guest, "b", 1));
        await cart.Set(guest, "b", 0);
        Assert.InRange(await Ttl(), TimeSpan.Zero, TimeSpan.FromHours(1));

        await cart.Add(user, "z");
        await cart.Set(user, "z", 2);
        await cart.Merge(guest, user);
        await cart.RemoveOrdered(user, Uuid(), ("a", 1));
        Assert.Equal("z:2 a:4", await cart.Get(user));
        Assert.Null(await redis.KeyTimeToLiveAsync(Key(user)));
    }

    [Fact]
    public async Task 토큰_원문을_키와_로그에_남기지_않는다()
    {
        var (guest, user) = (Guest(), User());
        await cart.Add(guest, "a");
        await cart.Get(guest);
        await Fails(StatusCode.NotFound, () => cart.Set(guest, "b", 1));
        var bad = new Owner { GuestToken = guest.GuestToken + "x" };
        Assert.DoesNotContain(guest.GuestToken, await Fails(StatusCode.InvalidArgument, () => cart.Get(bad)));
        // 저장된 값이 다른 형식이면 내부 오류다. 이때도 원인만 로그에 남는다.
        var broken = Guest();
        var redis = await Redis();
        await redis.StringSetAsync(Key(broken), "x", TimeSpan.FromMinutes(1));
        Assert.Equal("요청을 처리하지 못했습니다", await Fails(StatusCode.Internal, () => cart.Add(broken, "a")));
        await Fails(StatusCode.Internal, () => cart.Get(broken));

        Assert.True(await redis.KeyExistsAsync(Key(guest)));
        var keys = (string[])(await redis.ExecuteAsync("KEYS", "*"))!;
        Assert.DoesNotContain(keys, k => k.Contains(guest.GuestToken));
        await cart.Merge(guest, user);
        var logs = string.Join('\n', cart.Logs);
        Assert.Contains("shop.cart.v1.CartService/MergeCart", logs);
        Assert.Contains("요청 처리 실패", logs);
        Assert.DoesNotContain(guest.GuestToken, logs);
        Assert.DoesNotContain(broken.GuestToken, logs);
    }
}
