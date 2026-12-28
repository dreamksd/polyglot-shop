using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Text.Json.Nodes;
using Google.Protobuf;
using Google.Protobuf.Collections;
using Grpc.Core;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.Extensions.Logging;
using PolyglotShop.Carts.Tests.Otlp;
using static PolyglotShop.Carts.Tests.Instance;

namespace PolyglotShop.Carts.Tests;

/// <summary>받은 내용을 기억하는 가짜 OTLP 수집기.</summary>
public sealed class Collector : IAsyncDisposable
{
    private readonly WebApplication app;

    public ConcurrentQueue<byte[]> Raw { get; } = [];
    public ConcurrentQueue<TraceRequest> Traces { get; } = [];
    public ConcurrentQueue<MetricsRequest> Metrics { get; } = [];
    public string Url => app.Urls.First();

    private Collector()
    {
        var builder = WebApplication.CreateSlimBuilder();
        builder.WebHost.ConfigureKestrel(k => k.Listen(System.Net.IPAddress.Loopback, 0, l => l.Protocols = HttpProtocols.Http2));
        builder.Logging.ClearProviders();
        app = builder.Build();
        app.MapPost("/opentelemetry.proto.collector.{service}/Export", async (string service, HttpContext http) =>
        {
            using var body = new MemoryStream();
            await http.Request.Body.CopyToAsync(body);
            var message = body.ToArray()[5..]; // gRPC 프레임 머리
            Raw.Enqueue(message);
            if (service.StartsWith("trace")) Traces.Enqueue(TraceRequest.Parser.ParseFrom(message));
            else Metrics.Enqueue(MetricsRequest.Parser.ParseFrom(message));
            http.Response.ContentType = "application/grpc";
            await http.Response.Body.WriteAsync(new byte[5]);
            http.Response.AppendTrailer("grpc-status", "0");
        });
    }

    public static async Task<Collector> Start()
    {
        var collector = new Collector();
        await collector.app.StartAsync();
        return collector;
    }

    public ValueTask DisposeAsync() => app.DisposeAsync();
}

// 환경 변수를 바꾸고 프로세스 전체의 계측을 모으므로 다른 시험과 함께 실행하지 않는다.
[CollectionDefinition(DisableParallelization = true)]
public sealed class Alone;

[Collection(typeof(Alone))]
public sealed class TelemetryTests : IDisposable
{
    public void Dispose()
    {
        Environment.SetEnvironmentVariable("OTEL_EXPORTER_OTLP_ENDPOINT", null);
        Environment.SetEnvironmentVariable("OTEL_SERVICE_NAME", null);
    }

    private static Dictionary<string, string> Map(RepeatedField<KeyValue> attributes) =>
        attributes.GroupBy(a => a.Key).ToDictionary(g => g.Key, g => g.First().Value.StringValue);

    [Fact]
    public async Task 추적과_지표를_보내고_비밀_값은_넣지_않는다()
    {
        await using var collector = await Collector.Start();
        Environment.SetEnvironmentVariable("OTEL_EXPORTER_OTLP_ENDPOINT", collector.Url);
        Environment.SetEnvironmentVariable("OTEL_SERVICE_NAME", "cart-test");
        await using var cart = await Start();
        var (guest, user) = (Guest(), User());
        const string product = "product-in-argument";
        const string traceId = "0af7651916cd43dd8448eb211c80319c";
        await cart.Add(guest, product, 1, new Metadata { { "traceparent", $"00-{traceId}-b7ad6b7169203331-01" } });
        await cart.Get(guest);
        await Fails(StatusCode.NotFound, () => cart.Set(guest, "other", 1));
        await Fails(StatusCode.InvalidArgument, () => cart.Get(new() { GuestToken = guest.GuestToken + "x" }));
        await cart.Merge(guest, user);
        await cart.RemoveOrdered(user, Uuid(), (product, 1));
        await cart.Stop();

        var resources = collector.Traces.SelectMany(t => t.ResourceSpans).ToList();
        var spans = resources.SelectMany(r => r.ScopeSpans).SelectMany(s => s.Spans).ToList();
        Assert.DoesNotContain(spans, s => s.Name.Contains("Health") || s.Name.Contains("PING"));
        string Hex(ByteString b) => Convert.ToHexStringLower(b.Span);
        var linked = spans.Where(s => Hex(s.TraceId) == traceId).ToList();
        var server = Assert.Single(linked, s => s.Kind == 2);
        Assert.Equal("shop.cart.v1.CartService/AddItem", server.Name);
        Assert.Equal("b7ad6b7169203331", Hex(server.ParentSpanId));
        Assert.Equal("OK", Map(server.Attributes)["rpc.status_code"]);
        var redis = Assert.Single(linked, s => s.Kind == 3);
        Assert.Equal("EVAL add", redis.Name);
        Assert.Equal(server.SpanId, redis.ParentSpanId);
        Assert.Equal(new() { ["db.system.name"] = "redis", ["db.operation.name"] = "EVAL" }, Map(redis.Attributes));
        // 앞선 요청이 없으면 새 추적의 뿌리다.
        Assert.Contains(spans, s => s.Name.EndsWith("/GetCart") && s.ParentSpanId.IsEmpty);

        var attributes = Map(resources[0].Resource.Attributes);
        Assert.Equal("cart-test", attributes["service.name"]);
        Assert.Equal("test-sha", attributes["service.version"]);
        var metrics = collector.Metrics.SelectMany(m => m.ResourceMetrics).SelectMany(r => r.ScopeMetrics).SelectMany(s => s.Metrics).Select(m => m.Name).ToList();
        foreach (var name in new[] { "rpc.server.call.duration", "db.client.operation.duration", "dotnet.gc.collections" }) Assert.Contains(name, metrics);

        var sent = string.Concat(collector.Raw.Select(Encoding.Latin1.GetString));
        foreach (var secret in new[] { guest.GuestToken, Key(guest), Key(user), product, "redis.call" }) Assert.DoesNotContain(secret, sent);

        var line = cart.Logs.Select(l => JsonNode.Parse(l)!).Single(l => (string?)l["trace_id"] == traceId);
        Assert.Equal(Hex(server.SpanId), (string?)line["span_id"]);
        Assert.Equal("cart-test", (string?)line["service"]);
    }

    [Fact]
    public async Task 수집기가_멈춰_있어도_동작하고_제때_종료한다()
    {
        Environment.SetEnvironmentVariable("OTEL_EXPORTER_OTLP_ENDPOINT", "http://127.0.0.1:1");
        await using var cart = await Start();
        Assert.Equal("a:1", await cart.Add(User(), "a"));
        var begin = Stopwatch.GetTimestamp();
        await cart.Stop();
        Assert.InRange(Stopwatch.GetElapsedTime(begin).TotalSeconds, 0, 5);
        Assert.Contains(cart.Logs, l => l.Contains("OpenTelemetry 오류"));
    }
}
