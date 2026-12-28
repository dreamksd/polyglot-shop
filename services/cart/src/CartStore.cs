using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Security.Cryptography;
using System.Text;
using Shop.Cart.V1;
using StackExchange.Redis;

namespace PolyglotShop.Carts;

/// <summary>Redis에 닿지 못했거나 제때 답하지 않았다. 원인은 InnerException에 있다.</summary>
public sealed class StoreUnavailableException(Exception cause) : Exception("Redis를 사용할 수 없음", cause);

/// <summary>장바구니 하나의 Redis 키. 비회원 토큰은 해시만 남긴다.</summary>
public sealed record CartKey(string Name, bool IsGuest)
{
    public static CartKey User(string userId) => new($"cart:user:{userId}", false);

    public static CartKey Guest(string token) =>
        new($"cart:guest:{Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(token)))}", true);
}

public enum Outcome { Ok, NotFound, TooMany, TooManyKinds }

/// <summary>
/// 장바구니마다 sorted set 하나를 쓴다. 멤버는 상품 ID, 점수는 "담은 순번 × 100 + 수량"이다.
/// 키 하나로 순서와 수량을 함께 보관하고, 수량을 더하고 빼도 순서가 바뀌지 않는다.
/// </summary>
public sealed class CartStore : IDisposable
{
    private const int GuestTtlSeconds = 7 * 24 * 3600;
    private const int OrderMemorySeconds = 48 * 3600;
    private static readonly TimeSpan CommandTimeout = TimeSpan.FromMilliseconds(500);

    // 쓰기 스크립트는 첫 값으로 결과(Outcome)를, 이어서 상품 ID와 점수를 번갈아 돌려준다.
    private const string Common = """
        local MAX_QUANTITY, MAX_KINDS = 99, 50
        local function quantity(score) return tonumber(score) % 100 end
        local function append(key, id, n)
          local last = redis.call('ZRANGE', key, -1, -1, 'WITHSCORES')
          local position = last[2] and math.floor(tonumber(last[2]) / 100) + 1 or 1
          redis.call('ZADD', key, position * 100 + n, id)
        end
        local function expire(key, ttl)
          if tonumber(ttl) > 0 then redis.call('EXPIRE', key, ttl) end
        end
        local function cart(key)
          return {'Ok', unpack(redis.call('ZRANGE', key, 0, -1, 'WITHSCORES'))}
        end

        """;

    // KEYS: 장바구니. ARGV: 만료(초, 0이면 없음), 상품, 더할 수량
    private const string AddScript = Common + """
        local score = redis.call('ZSCORE', KEYS[1], ARGV[2])
        if score then
          if quantity(score) + ARGV[3] > MAX_QUANTITY then return {'TooMany'} end
          redis.call('ZINCRBY', KEYS[1], ARGV[3], ARGV[2])
        else
          if redis.call('ZCARD', KEYS[1]) >= MAX_KINDS then return {'TooManyKinds'} end
          append(KEYS[1], ARGV[2], ARGV[3])
        end
        expire(KEYS[1], ARGV[1])
        return cart(KEYS[1])
        """;

    // KEYS: 장바구니. ARGV: 만료(초, 0이면 없음), 상품, 새 수량
    private const string SetScript = Common + """
        local score = redis.call('ZSCORE', KEYS[1], ARGV[2])
        local n = tonumber(ARGV[3])
        if score then
          if n == 0 then
            redis.call('ZREM', KEYS[1], ARGV[2])
          else
            redis.call('ZINCRBY', KEYS[1], n - quantity(score), ARGV[2])
          end
          expire(KEYS[1], ARGV[1])
        elseif n > 0 then
          return {'NotFound'}
        end
        return cart(KEYS[1])
        """;

    // KEYS: 비회원 장바구니, 회원 장바구니. 비회원 쪽을 함께 지우므로 다시 실행해도 더할 것이 없다.
    private const string MergeScript = Common + """
        local guest = redis.call('ZRANGE', KEYS[1], 0, -1, 'WITHSCORES')
        for i = 1, #guest, 2 do
          local id, n = guest[i], quantity(guest[i + 1])
          local score = redis.call('ZSCORE', KEYS[2], id)
          if score then
            redis.call('ZINCRBY', KEYS[2], math.min(n, MAX_QUANTITY - quantity(score)), id)
          elseif redis.call('ZCARD', KEYS[2]) < MAX_KINDS then
            append(KEYS[2], id, n)
          end
        end
        redis.call('DEL', KEYS[1])
        return cart(KEYS[2])
        """;

    // KEYS: 회원 장바구니, 처리한 주문(점수는 처리한 시각). ARGV: 기억할 시간(초), 주문, 이어서 상품과 수량을 번갈아.
    // 처리한 주문에는 만료 시간을 두지 않고 다음 주문 때 오래된 것을 지운다. 만료 시간이 있으면 Redis 메모리가 찼을 때
    // (volatile-ttl) 비회원 장바구니보다 먼저 지워져, 다시 보낸 요청이 수량을 두 번 뺄 수 있다.
    private const string RemoveOrderedScript = Common + """
        local now = tonumber(redis.call('TIME')[1])
        redis.call('ZREMRANGEBYSCORE', KEYS[2], '-inf', now - ARGV[1])
        if redis.call('ZADD', KEYS[2], 'NX', now, ARGV[2]) == 0 then return {'Ok'} end
        for i = 3, #ARGV, 2 do
          local score = redis.call('ZSCORE', KEYS[1], ARGV[i])
          if score and quantity(score) > tonumber(ARGV[i + 1]) then
            redis.call('ZINCRBY', KEYS[1], -ARGV[i + 1], ARGV[i])
          elseif score then
            redis.call('ZREM', KEYS[1], ARGV[i])
          end
        end
        return {'Ok'}
        """;

    private readonly ConnectionMultiplexer connection;
    private readonly IDatabase redis;
    private readonly ActivitySource source;
    private readonly Histogram<double> duration;

    private CartStore(ConnectionMultiplexer connection, Telemetry telemetry)
    {
        this.connection = connection;
        redis = connection.GetDatabase();
        source = telemetry.Source;
        duration = telemetry.Duration("db.client.operation.duration", [0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1, 5, 10]);
    }

    /// <summary>Redis가 없어도 돌아온다. 그 뒤로 1초마다 다시 접속한다.</summary>
    public static async Task<CartStore> Connect(Settings settings, Telemetry telemetry)
    {
        var timeout = (int)CommandTimeout.TotalMilliseconds;
        return new(await ConnectionMultiplexer.ConnectAsync(new ConfigurationOptions
        {
            EndPoints = { { settings.RedisHost, settings.RedisPort } },
            ClientName = "cart",
            AbortOnConnectFail = false,
            ConnectRetry = 1,
            ConnectTimeout = 1000,
            AsyncTimeout = timeout,
            SyncTimeout = timeout,
            ReconnectRetryPolicy = new LinearRetry(1000),
            // 끊긴 동안 요청을 쌓아 두지 않고 바로 실패시킨다.
            BacklogPolicy = BacklogPolicy.FailFast,
            IncludeDetailInExceptions = false,
            // Redis 하나만 쓰므로 구독 연결과 서버 구성 조회는 필요 없다.
            CommandMap = CommandMap.Create(["SUBSCRIBE", "PSUBSCRIBE", "CONFIG", "CLUSTER"], available: false),
            ConfigurationChannel = "",
            TieBreaker = "",
        }), telemetry);
    }

    public async Task<IReadOnlyList<Item>> Get(CartKey key) =>
        [.. (await Run("ZRANGE", null, () => redis.SortedSetRangeByRankWithScoresAsync(key.Name)))
            .Select(e => ToItem(e.Element!, e.Score))];

    public Task<(Outcome, IReadOnlyList<Item>)> Add(CartKey key, string productId, int quantity) =>
        Eval("add", AddScript, [key.Name], [Ttl(key), productId, quantity]);

    public Task<(Outcome, IReadOnlyList<Item>)> SetQuantity(CartKey key, string productId, int quantity) =>
        Eval("set_quantity", SetScript, [key.Name], [Ttl(key), productId, quantity]);

    public Task<(Outcome, IReadOnlyList<Item>)> Merge(CartKey guest, CartKey user) =>
        Eval("merge", MergeScript, [guest.Name, user.Name], []);

    public Task RemoveOrdered(string userId, string orderId, IEnumerable<Item> items) =>
        Eval("remove_ordered", RemoveOrderedScript, [CartKey.User(userId).Name, $"cart:orders:{userId}"],
            [OrderMemorySeconds, orderId, .. items.SelectMany(i => new RedisValue[] { i.ProductId, i.Quantity })]);

    /// <summary>
    /// 상태 확인. 실패하면 원인을 돌려준다. 주기적인 확인이 추적과 지표를 채우지 않도록 계측하지 않는다.
    /// </summary>
    public async Task<Exception?> Ping()
    {
        try
        {
            await redis.PingAsync().WaitAsync(CommandTimeout);
            return null;
        }
        catch (Exception e)
        {
            return e;
        }
    }

    public void Dispose() => connection.Dispose();

    private static int Ttl(CartKey key) => key.IsGuest ? GuestTtlSeconds : 0;

    private static Item ToItem(string productId, double score) => new() { ProductId = productId, Quantity = (int)(score % 100) };

    private async Task<(Outcome, IReadOnlyList<Item>)> Eval(string name, string script, RedisKey[] keys, RedisValue[] args)
    {
        // 스크립트를 매번 함께 보낸다. Redis가 재시작해 스크립트를 잊어도 영향이 없다.
        var result = (RedisResult[])(await Run("EVAL", name, () => redis.ScriptEvaluateAsync(script, keys, args, CommandFlags.NoScriptCache)))!;
        return (Enum.Parse<Outcome>((string)result[0]!),
            [.. result.Skip(1).Chunk(2).Select(pair => ToItem((string)pair[0]!, (double)pair[1]))]);
    }

    /// <summary>명령과 스크립트의 이름만 기록한다. 키와 인자는 추적에도 로그에도 남기지 않는다.</summary>
    private async Task<T> Run<T>(string operation, string? script, Func<Task<T>> command)
    {
        using var span = source.StartActivity(script is null ? operation : $"{operation} {script}", ActivityKind.Client, default(ActivityContext),
            [new("db.system.name", "redis"), new("db.operation.name", operation)]);
        var begin = Stopwatch.GetTimestamp();
        try
        {
            // 라이브러리는 시간 초과를 1초마다 확인하므로 여기서 정확히 끊는다.
            return await command().WaitAsync(CommandTimeout);
        }
        catch (Exception e)
        {
            span?.SetStatus(ActivityStatusCode.Error);
            if (IsUnavailable(e)) throw new StoreUnavailableException(e);
            throw;
        }
        finally
        {
            duration.Record(Stopwatch.GetElapsedTime(begin).TotalSeconds, new("db.system.name", "redis"), new("db.operation.name", operation));
        }
    }

    private static bool IsUnavailable(Exception e) => e switch
    {
        RedisConnectionException or TimeoutException => true,
        // 메모리 부족, 시작 중, 디스크 오류, 오래 걸리는 스크립트
        RedisServerException => e.Message.Split(' ')[0] is "OOM" or "LOADING" or "MISCONF" or "BUSY",
        _ => false,
    };
}
