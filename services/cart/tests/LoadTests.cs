using Grpc.Core;
using Grpc.Net.Client;
using Shop.Cart.V1;

namespace PolyglotShop.Carts.Tests;

/// <summary>test.sh가 런타임 이미지에 부하를 줄 때만 실행한다.</summary>
public sealed class LoadTests
{
    private const int Workers = 50;
    private const int Rounds = 49;

    public static bool Enabled => Target is not null;
    private static string? Target => Environment.GetEnvironmentVariable("LOAD_TARGET");

    /// <summary>
    /// 50명이 동시에 장바구니를 채우며 가득 찬 장바구니를 조회한다. 컴퓨터가 바빠 제한 시간을 넘긴 요청은
    /// UNAVAILABLE이어도 되지만 5%를 넘으면 안 되고, 모두 성공한 장바구니는 수량이 정확해야 한다.
    /// </summary>
    [Fact(Skip = "LOAD_TARGET이 없음", SkipUnless = nameof(Enabled))]
    public async Task 부하()
    {
        // test.sh가 로그와 Redis 키에 남았는지 찾아볼 토큰
        var shared = new Owner { GuestToken = Environment.GetEnvironmentVariable("LOAD_TOKEN") };
        using var channel = GrpcChannel.ForAddress($"http://{Target}");
        var client = new CartService.CartServiceClient(channel);
        CallOptions Options() => new(deadline: DateTime.UtcNow.AddSeconds(20));
        Item Product(int i) => new() { ProductId = $"{new string('p', 95)}{i}", Quantity = 1 };
        for (var i = 0; i < 50; i++) await client.AddItemAsync(new() { Owner = shared, Item = Product(i) }, Options());

        var unavailable = await Task.WhenAll(Enumerable.Range(0, Workers).Select(async _ =>
        {
            var (user, failed) = (Instance.User(), 0);
            async Task<Cart?> Try(AsyncUnaryCall<Cart> call)
            {
                try
                {
                    return await call;
                }
                catch (RpcException e) when (e.StatusCode == StatusCode.Unavailable)
                {
                    failed++;
                    return null;
                }
            }
            for (var round = 0; round < Rounds; round++)
            {
                await Try(client.AddItemAsync(new() { Owner = user, Item = Product(round) }, Options()));
                var full = await Try(client.GetCartAsync(new() { Owner = shared }, Options()));
                Assert.Equal(50, full?.Items.Count ?? 50);
            }
            var cart = await Try(client.AddItemAsync(new() { Owner = user, Item = Product(0) }, Options()));
            if (failed == 0) Assert.Equal([2, .. Enumerable.Repeat(1, Rounds - 1)], cart!.Items.Select(i => i.Quantity));
            return failed;
        }));
        var total = Workers * ((2 * Rounds) + 1);
        Console.WriteLine($"요청 {total}개, UNAVAILABLE {unavailable.Sum()}개");
        Assert.InRange(unavailable.Sum(), 0, total / 20);
    }
}
