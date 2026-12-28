using System.Diagnostics;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace PolyglotShop.Carts;

/// <summary>한 줄 JSON 로거. 요청 처리 중이면 trace_id와 span_id를 붙인다.</summary>
public sealed class Log(Action<string>? write = null) : ILoggerProvider
{
    private static readonly JsonSerializerOptions Json = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    private readonly Action<string> write = write ?? Console.Out.WriteLine;

    public static string ServiceName => Settings.Read("OTEL_SERVICE_NAME", "cart");

    public void Info(string msg, params (string Name, JsonNode? Value)[] fields) => Write("INFO", msg, fields);
    public void Warn(string msg, params (string Name, JsonNode? Value)[] fields) => Write("WARN", msg, fields);
    public void Error(string msg, params (string Name, JsonNode? Value)[] fields) => Write("ERROR", msg, fields);

    private void Write(string level, string msg, (string Name, JsonNode? Value)[] fields)
    {
        var line = new JsonObject
        {
            ["time"] = DateTime.UtcNow.ToString("O"),
            ["level"] = level,
            ["msg"] = msg,
            ["service"] = ServiceName,
        };
        foreach (var (name, value) in fields) line[name] = value;
        if (Activity.Current is { } span)
        {
            line["trace_id"] = span.TraceId.ToHexString();
            line["span_id"] = span.SpanId.ToHexString();
        }
        write(line.ToJsonString(Json));
    }

    // ASP.NET Core의 경고와 오류도 같은 형식으로 남긴다.
    ILogger ILoggerProvider.CreateLogger(string category) => new Framework(this, category);
    void IDisposable.Dispose() { }

    private sealed class Framework(Log log, string category) : ILogger
    {
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel level) => level is >= LogLevel.Warning and < LogLevel.None;

        public void Log<TState>(LogLevel level, EventId id, TState state, Exception? e, Func<TState, Exception?, string> format)
        {
            if (!IsEnabled(level)) return;
            var fields = new (string, JsonNode?)[] { ("source", category), ("error", e?.ToString()) };
            log.Write(level == LogLevel.Warning ? "WARN" : "ERROR", format(state, e), e is null ? fields[..1] : fields);
        }
    }
}
