using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Text.RegularExpressions;
using Grpc.Core;
using Grpc.Core.Interceptors;

namespace PolyglotShop.Carts;

/// <summary>
/// 요청마다 추적, 지표, 로그를 남긴다. 메서드와 결과 코드만 기록하고,
/// 예상하지 못한 오류는 원인을 로그에만 적는다.
/// </summary>
public sealed class Rpc(Telemetry telemetry, Log log) : Interceptor
{
    private static readonly Dictionary<StatusCode, string> Codes = Enum.GetValues<StatusCode>()
        .ToDictionary(c => c, c => Regex.Replace(c.ToString(), "(?<=[a-z])(?=[A-Z])", "_").ToUpperInvariant());

    private readonly Histogram<double> duration = telemetry.Duration(
        "rpc.server.call.duration", [0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10]);

    public override async Task<TResponse> UnaryServerHandler<TRequest, TResponse>(
        TRequest request, ServerCallContext context, UnaryServerMethod<TRequest, TResponse> next)
    {
        var begin = Stopwatch.GetTimestamp();
        var method = context.Method.TrimStart('/');
        // ASP.NET Core가 만든, 내보내지 않는 span이 부모가 되지 않게 한다.
        Activity.Current = null;
        ActivityContext.TryParse(context.RequestHeaders.GetValue("traceparent"), context.RequestHeaders.GetValue("tracestate"), true, out var parent);
        using var span = telemetry.Source.StartActivity(method, ActivityKind.Server, parent, [new("rpc.system.name", "grpc"), new("rpc.method", method)]);

        TResponse? response = null;
        RpcException? error = null;
        try
        {
            response = await next(request, context);
        }
        catch (Exception e)
        {
            error = ToRpcException(e);
        }

        // 호출자가 이미 떠났으면 결과가 전달되지 않는다.
        var code = context.CancellationToken.IsCancellationRequested ? StatusCode.Cancelled : error?.StatusCode ?? StatusCode.OK;
        var elapsed = Stopwatch.GetElapsedTime(begin);
        duration.Record(elapsed.TotalSeconds, new("rpc.system.name", "grpc"), new("rpc.method", method), new("rpc.status_code", Codes[code]));
        span?.SetTag("rpc.status_code", Codes[code]);
        var failed = code is StatusCode.Internal or StatusCode.Unavailable;
        if (failed) span?.SetStatus(ActivityStatusCode.Error);
        (failed ? log.Error : (Action<string, (string, System.Text.Json.Nodes.JsonNode?)[]>)log.Info)(
            "요청 처리", [("method", method), ("code", Codes[code]), ("duration_ms", Math.Round(elapsed.TotalMilliseconds, 3))]);
        return error is null ? response! : throw error;
    }

    private RpcException ToRpcException(Exception e)
    {
        switch (e)
        {
            case RpcException rpc:
                return rpc;
            case StoreUnavailableException:
                log.Error("Redis를 사용할 수 없음", ("error", e.InnerException?.Message));
                return new(new Status(StatusCode.Unavailable, "장바구니를 잠시 사용할 수 없습니다"));
            default:
                log.Error("요청 처리 실패", ("error", e.ToString()));
                return new(new Status(StatusCode.Internal, "요청을 처리하지 못했습니다"));
        }
    }
}
