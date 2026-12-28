using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Diagnostics.Tracing;
using System.Globalization;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using OpenTelemetry.Trace;

namespace PolyglotShop.Carts;

/// <summary>
/// 표준 OTEL_* 환경 변수로 추적과 지표를 켠다. OTEL_EXPORTER_OTLP_ENDPOINT가 없으면 아무것도 내보내지 않는다.
///
/// 자동 계측 라이브러리는 쓰지 않는다. 무엇을 기록하는지 Rpc.cs와 CartStore.cs에서 모두 볼 수 있어야
/// 토큰, Redis 키, 스크립트 인자가 섞이지 않는다고 확신할 수 있다.
/// </summary>
public sealed class Telemetry : IDisposable
{
    private const string Scope = "polyglot-shop/cart";
    private const int ShutdownTimeoutMs = 3000;

    private readonly TracerProvider? tracers;
    private readonly MeterProvider? meters;
    private readonly ErrorLog? errors;

    public ActivitySource Source { get; } = new(Scope);
    public Meter Meter { get; } = new(Scope);

    public Telemetry(string version, Log log)
    {
        if (Settings.Read("OTEL_EXPORTER_OTLP_ENDPOINT", "") == "") return;
        errors = new ErrorLog(log);
        var resource = ResourceBuilder.CreateDefault().AddService(Log.ServiceName, serviceVersion: version);
        // exporter는 접속을 기다리지 않으므로 수집기가 없어도 시작이 늦어지지 않는다.
        tracers = Sdk.CreateTracerProviderBuilder().SetResourceBuilder(resource).AddSource(Scope).AddOtlpExporter().Build();
        meters = Sdk.CreateMeterProviderBuilder().SetResourceBuilder(resource).AddMeter(Scope, "System.Runtime").AddOtlpExporter().Build();
    }

    public Histogram<double> Duration(string name, double[] buckets) =>
        Meter.CreateHistogram(name, "s", advice: new InstrumentAdvice<double> { HistogramBucketBoundaries = buckets });

    /// <summary>남은 추적과 지표를 보낸다. 수집기가 답하지 않으면 3초 뒤 포기한다.</summary>
    public Task Shutdown() => Task.WhenAll(
        Task.Run(() => tracers?.Shutdown(ShutdownTimeoutMs)),
        Task.Run(() => meters?.Shutdown(ShutdownTimeoutMs)));

    public void Dispose()
    {
        tracers?.Dispose();
        meters?.Dispose();
        errors?.Dispose();
        Source.Dispose();
        Meter.Dispose();
    }

    /// <summary>SDK는 수집기 오류를 EventSource로만 알린다. 다른 로그와 같은 JSON으로 남긴다.</summary>
    private sealed class ErrorLog(Log log) : EventListener
    {
        protected override void OnEventSourceCreated(EventSource source)
        {
            if (source.Name.StartsWith("OpenTelemetry", StringComparison.Ordinal)) EnableEvents(source, EventLevel.Warning);
        }

        protected override void OnEventWritten(EventWrittenEventArgs e)
        {
            if (e.EventName == "MetricInstrumentIgnored") return; // 일부러 모으지 않는 ASP.NET Core의 지표
            var text = string.Format(CultureInfo.InvariantCulture, e.Message ?? e.EventName ?? "", e.Payload?.ToArray() ?? []);
            log.Warn("OpenTelemetry 오류", ("error", text.Split('\n')[0].Trim())); // 뒤에는 스택이 이어진다.
        }
    }
}
