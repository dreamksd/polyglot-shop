using System.Net;
using System.Net.Http.Headers;

namespace PolyglotShop.Carts;

public static class Healthcheck
{
    // gRPC 프레임: 압축 여부 1바이트, 길이 4바이트, 본문.
    private static readonly byte[] EmptyRequest = new byte[5];
    private static readonly byte[] Serving = [0, 0, 0, 0, 2, 0x08, 0x01]; // HealthCheckResponse{status: SERVING}

    /// <summary>
    /// 실행 중인 서비스의 grpc.health.v1.Health/Check가 SERVING이면 0, 아니면 1.
    /// 서비스와 같은 컨테이너의 메모리를 쓰며 자주 실행되므로 gRPC 라이브러리를 불러오지 않는다.
    /// </summary>
    public static async Task<int> Run(int port)
    {
        using var client = new HttpClient(new SocketsHttpHandler { UseProxy = false }) { Timeout = TimeSpan.FromSeconds(2) };
        using var request = new HttpRequestMessage(HttpMethod.Post, $"http://127.0.0.1:{port}/grpc.health.v1.Health/Check")
        {
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionExact,
            Content = new ByteArrayContent(EmptyRequest) { Headers = { ContentType = new MediaTypeHeaderValue("application/grpc") } },
        };
        request.Headers.TE.Add(new TransferCodingWithQualityHeaderValue("trailers"));
        try
        {
            using var response = await client.SendAsync(request);
            return (await response.Content.ReadAsByteArrayAsync()).AsSpan().SequenceEqual(Serving) ? 0 : 1;
        }
        catch (Exception e) when (e is HttpRequestException or OperationCanceledException or IOException)
        {
            return 1;
        }
    }
}
