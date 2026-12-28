using System.Diagnostics;
using Grpc.Core;
using static Grpc.Health.V1.HealthCheckResponse.Types;
using static PolyglotShop.Carts.Tests.Instance;

namespace PolyglotShop.Carts.Tests;

public sealed class OutageTests
{
    private static async Task CheckOutage(Instance cart)
    {
        var (user, guest) = (User(), Guest());
        Func<Task>[] calls =
        [
            () => cart.Get(user), () => cart.Add(guest, "a"), () => cart.Set(user, "a", 1),
            () => cart.Merge(guest, user), () => cart.RemoveOrdered(user, Uuid(), ("a", 1)),
        ];
        // 끊긴 직후와 끊긴 것을 안 뒤에 모두 1초 안에 답한다.
        for (var round = 0; round < 2; round++)
        {
            await Task.WhenAll(calls.Select(async call =>
            {
                var begin = Stopwatch.GetTimestamp();
                Assert.Equal("장바구니를 잠시 사용할 수 없습니다", await Fails(StatusCode.Unavailable, call));
                var ms = Stopwatch.GetElapsedTime(begin).TotalMilliseconds;
                Assert.True(ms < 1000, $"{ms}ms\n" + string.Join("\n", cart.Logs));
            }));
            await cart.Becomes(ServingStatus.NotServing);
        }
    }

    [Fact]
    public async Task 끊겼다_돌아오면_재시작_없이_회복한다()
    {
        using var proxy = new RedisProxy();
        await using var cart = await Start(proxy.Port);
        var user = User();
        await cart.Add(user, "a");
        proxy.Stop();
        await CheckOutage(cart);
        // 끊긴 동안의 요청을 쌓아 두었다가 나중에 실행하지 않는다.
        for (var i = 0; i < 20; i++) await Fails(StatusCode.Unavailable, () => cart.Add(user, "a"));
        proxy.Start();
        await cart.Becomes(ServingStatus.Serving);
        await Task.Delay(500, TestContext.Current.CancellationToken);
        Assert.Equal("a:1", await cart.Get(user));
        Assert.Equal("a:2", await cart.Add(user, "a"));
    }

    [Fact]
    public async Task 연결은_있는데_응답이_멈춰도_회복한다()
    {
        using var proxy = new RedisProxy();
        await using var cart = await Start(proxy.Port);
        var user = User();
        await cart.Add(user, "a");
        proxy.Freeze();
        await CheckOutage(cart);
        proxy.Thaw();
        await cart.Becomes(ServingStatus.Serving);
        Assert.Equal("a:1", await cart.Get(user));
    }

    [Fact]
    public async Task 늦게_뜬_Redis에도_연결한다()
    {
        using var proxy = new RedisProxy();
        proxy.Stop();
        await using var cart = await Start(proxy.Port, ready: false);
        await CheckOutage(cart);
        proxy.Start();
        await cart.Becomes(ServingStatus.Serving);
        Assert.Equal("a:1", await cart.Add(User(), "a"));
    }

    [Fact]
    public async Task Redis가_멈춘_상태에서도_제때_종료한다()
    {
        using var proxy = new RedisProxy();
        await using var cart = await Start(proxy.Port);
        proxy.Freeze();
        var pending = Fails(StatusCode.Unavailable, () => cart.Get(User()));
        await Task.Delay(100, TestContext.Current.CancellationToken);
        var begin = Stopwatch.GetTimestamp();
        await cart.Stop();
        Assert.InRange(Stopwatch.GetElapsedTime(begin).TotalSeconds, 0, 9);
        await pending; // 처리 중이던 요청도 답을 받는다.
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("redis")]
    [InlineData(":6379")]
    [InlineData("redis:")]
    [InlineData("redis:0")]
    [InlineData("redis:65536")]
    [InlineData("redis:6379,password=x")]
    public void 잘못된_REDIS_ADDR을_거절한다(string? address) => Assert.Throws<ArgumentException>(() => Settings.ParseAddress(address));
}
