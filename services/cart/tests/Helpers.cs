using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using Grpc.Core;
using Grpc.Health.V1;
using Grpc.Net.Client;
using Shop.Cart.V1;
using StackExchange.Redis;

namespace PolyglotShop.Carts.Tests;

/// <summary>테스트 프로세스 안에서 실행한 서비스 하나와 그 클라이언트.</summary>
public sealed class Instance : IAsyncDisposable
{
    public static readonly (string Host, int Port) RedisAddress = Settings.ParseAddress(Environment.GetEnvironmentVariable("REDIS_ADDR"));
    private static readonly Lazy<Task<ConnectionMultiplexer>> Connection =
        new(() => ConnectionMultiplexer.ConnectAsync($"{RedisAddress.Host}:{RedisAddress.Port},allowAdmin=true"));

    private readonly GrpcChannel channel;
    private readonly Server server;
    private Task? stopped;

    public ConcurrentQueue<string> Logs { get; }
    public CartService.CartServiceClient Client { get; }
    public Health.HealthClient Health { get; }

    private Instance(Server server, ConcurrentQueue<string> logs)
    {
        (this.server, Logs) = (server, logs);
        channel = GrpcChannel.ForAddress($"http://localhost:{server.Port}");
        Client = new(channel);
        Health = new(channel);
    }

    /// <summary>테스트가 직접 확인할 때 쓰는 Redis 연결.</summary>
    public static async Task<IDatabase> Redis() => (await Connection.Value).GetDatabase();

    public static async Task<Instance> Start(int? redisPort = null, bool ready = true)
    {
        var logs = new ConcurrentQueue<string>();
        var (host, port) = redisPort is { } p ? ("127.0.0.1", p) : RedisAddress;
        var instance = new Instance(await Server.Start(new(host, port, 0, "test-sha"), new Log(logs.Enqueue)), logs);
        // 테스트 클라이언트의 첫 연결에 걸리는 시간이 응답 시간 측정에 섞이지 않게, 준비되지 않은 상태도 한 번 확인한다.
        await instance.Becomes(ready ? HealthCheckResponse.Types.ServingStatus.Serving : HealthCheckResponse.Types.ServingStatus.NotServing);
        return instance;
    }

    public async Task Becomes(HealthCheckResponse.Types.ServingStatus status)
    {
        foreach (var service in new[] { "", "shop.cart.v1.CartService" })
        {
            await Eventually($"health {status}", async () => (await Health.CheckAsync(new() { Service = service })).Status == status);
        }
    }

    public async Task<string> Add(Owner owner, string product, int quantity = 1, Metadata? headers = null) =>
        Show(await Client.AddItemAsync(new() { Owner = owner, Item = new() { ProductId = product, Quantity = quantity } }, headers));

    public async Task<string> Set(Owner owner, string product, int quantity) =>
        Show(await Client.SetItemQuantityAsync(new() { Owner = owner, ProductId = product, Quantity = quantity }));

    public async Task<string> Get(Owner owner) => Show(await Client.GetCartAsync(new() { Owner = owner }));

    public async Task<string> Merge(Owner guest, Owner user) =>
        Show(await Client.MergeCartAsync(new() { GuestToken = guest.GuestToken, UserId = user.UserId }));

    public async Task RemoveOrdered(Owner user, string order, params (string Product, int Quantity)[] items) =>
        await Client.RemoveOrderedItemsAsync(Ordered(user.UserId, order, items));

    public static RemoveOrderedItemsRequest Ordered(string user, string order, params (string Product, int Quantity)[] items) =>
        new() { UserId = user, OrderId = order, Items = { items.Select(i => new Item { ProductId = i.Product, Quantity = i.Quantity }) } };

    /// <summary>비교하기 쉬운 모양: "a:1 b:2"</summary>
    private static string Show(Cart cart) => string.Join(' ', cart.Items.Select(i => $"{i.ProductId}:{i.Quantity}"));

    public static string Uuid() => Guid.NewGuid().ToString();
    public static Owner User() => new() { UserId = Uuid() };
    public static Owner Guest() =>
        new() { GuestToken = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32)).TrimEnd('=').Replace('+', '-').Replace('/', '_') };

    public static string Key(Owner owner) => owner.OwnerCase == Owner.OwnerOneofCase.UserId
        ? $"cart:user:{owner.UserId}"
        : $"cart:guest:{Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(owner.GuestToken)))}";

    /// <summary>지정한 코드로 실패하는지 확인하고 오류 문구를 돌려준다.</summary>
    public static async Task<string> Fails(StatusCode code, Func<Task> call)
    {
        var e = await Assert.ThrowsAsync<RpcException>(call);
        Assert.Equal(code, e.StatusCode);
        return e.Status.Detail;
    }

    public static async Task Eventually(string what, Func<Task<bool>> condition)
    {
        var begin = Stopwatch.GetTimestamp();
        while (!await condition())
        {
            Assert.True(Stopwatch.GetElapsedTime(begin) < TimeSpan.FromSeconds(10), $"10초 안에 되지 않음: {what}");
            await Task.Delay(50);
        }
    }

    public Task Stop() => stopped ??= server.Stop();

    public async ValueTask DisposeAsync()
    {
        channel.Dispose();
        await Stop();
    }
}

/// <summary>Redis 앞에 두고 끊거나 멈추는 프록시.</summary>
public sealed class RedisProxy : IDisposable
{
    private readonly ConcurrentBag<Socket> sockets = [];
    private readonly ManualResetEventSlim flowing = new(true);
    private TcpListener? listener;

    public int Port { get; private set; }

    public RedisProxy() => Start();

    public void Start()
    {
        listener = new TcpListener(IPAddress.Loopback, Port);
        listener.Start();
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        _ = Accept(listener);
    }

    /// <summary>연결을 모두 끊고 새 연결도 받지 않는다.</summary>
    public void Stop()
    {
        listener?.Stop();
        while (sockets.TryTake(out var socket)) socket.Dispose();
    }

    /// <summary>연결은 둔 채 데이터를 전하지 않는다.</summary>
    public void Freeze() => flowing.Reset();
    public void Thaw() => flowing.Set();

    private async Task Accept(TcpListener from)
    {
        try
        {
            while (true)
            {
                var client = await from.AcceptSocketAsync();
                var redis = new Socket(SocketType.Stream, ProtocolType.Tcp);
                sockets.Add(client);
                sockets.Add(redis);
                await redis.ConnectAsync(Instance.RedisAddress.Host, Instance.RedisAddress.Port);
                Pump(client, redis);
                Pump(redis, client);
            }
        }
        catch (Exception e) when (e is SocketException or ObjectDisposedException or InvalidOperationException) { }
    }

    private void Pump(Socket from, Socket to) => new Thread(() =>
    {
        var buffer = new byte[16 * 1024];
        try
        {
            while (from.Receive(buffer) is > 0 and var n)
            {
                flowing.Wait();
                to.Send(buffer, n, SocketFlags.None);
            }
        }
        catch (Exception e) when (e is SocketException or ObjectDisposedException) { }
        from.Dispose();
        to.Dispose();
    }) { IsBackground = true }.Start();

    public void Dispose()
    {
        Stop();
        Thaw();
    }
}
