namespace PolyglotShop.Carts;

public sealed record Settings(string RedisHost, int RedisPort, int Port, string Version)
{
    public static Settings FromEnvironment()
    {
        var (host, port) = ParseAddress(Environment.GetEnvironmentVariable("REDIS_ADDR"));
        return new(host, port, ReadPort(), Read("SERVICE_VERSION", "dev"));
    }

    public static int ReadPort() =>
        TryPort(Read("PORT", "50051"), out var port) ? port : throw new ArgumentException("PORT는 1에서 65535 사이의 정수여야 합니다");

    public static (string Host, int Port) ParseAddress(string? address)
    {
        var colon = address?.LastIndexOf(':') ?? -1;
        if (colon > 0 && TryPort(address![(colon + 1)..], out var port)) return (address[..colon], port);
        throw new ArgumentException("REDIS_ADDR이 없거나 '호스트:포트' 형식이 아닙니다");
    }

    public static string Read(string name, string fallback) =>
        Environment.GetEnvironmentVariable(name) is { Length: > 0 } value ? value : fallback;

    private static bool TryPort(string text, out int port) =>
        int.TryParse(text, System.Globalization.NumberStyles.None, null, out port) && port is >= 1 and <= 65535;
}
