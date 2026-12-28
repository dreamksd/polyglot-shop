using System.Runtime.InteropServices;
using Grpc.HealthCheck;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using static Grpc.Health.V1.HealthCheckResponse.Types;

namespace PolyglotShop.Carts;

public sealed class Server
{
    private const string ServiceName = "shop.cart.v1.CartService";
    // 가장 큰 요청(주문 상품 50개)도 6KB를 넘지 않는다.
    private const int MaxRequestBytes = 64 * 1024;
    private static readonly TimeSpan ProbeInterval = TimeSpan.FromSeconds(1);
    // 추적을 보내는 3초와 더해 종료 제한 10초보다 작아야 한다.
    private static readonly TimeSpan DrainTimeout = TimeSpan.FromSeconds(5);

    private readonly WebApplication app;
    private readonly CartStore store;
    private readonly Telemetry telemetry;
    private readonly Log log;
    private readonly HealthServiceImpl health = new();
    private readonly CancellationTokenSource stopping = new();
    private Task probing = Task.CompletedTask;

    public int Port { get; private set; }

    /// <summary>SIGTERM을 받을 때까지 실행하고 종료 코드를 돌려준다.</summary>
    public static async Task<int> Run()
    {
        var log = new Log();
        try
        {
            var terminated = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            void Terminate(PosixSignalContext signal)
            {
                signal.Cancel = true;
                terminated.TrySetResult();
            }
            using var term = PosixSignalRegistration.Create(PosixSignal.SIGTERM, Terminate);
            using var interrupt = PosixSignalRegistration.Create(PosixSignal.SIGINT, Terminate);
            var server = await Start(Settings.FromEnvironment(), log);
            await terminated.Task;
            await server.Stop();
            return 0;
        }
        catch (Exception e)
        {
            log.Error("서비스 종료", ("error", e.Message));
            return 1;
        }
    }

    /// <summary>Redis가 없어도 시작한다. 연결될 때까지 health는 NOT_SERVING, 요청은 UNAVAILABLE이다.</summary>
    public static async Task<Server> Start(Settings settings, Log log)
    {
        var telemetry = new Telemetry(settings.Version, log);
        var server = new Server(settings, telemetry, await CartStore.Connect(settings, telemetry), log);
        await server.app.StartAsync();
        var addresses = server.app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()!.Addresses;
        server.Port = new Uri(addresses.First().Replace("[::]", "localhost")).Port;
        log.Info("서비스 시작", ("port", server.Port), ("version", settings.Version));
        server.probing = server.Probe();
        return server;
    }

    private Server(Settings settings, Telemetry telemetry, CartStore store, Log log)
    {
        (this.telemetry, this.store, this.log) = (telemetry, store, log);
        SetHealth(ServingStatus.NotServing);
        // 설정 파일과 ASPNETCORE_* 환경 변수를 읽지 않는 빈 구성에 필요한 것만 더한다.
        var builder = WebApplication.CreateEmptyBuilder(new());
        builder.Logging.AddProvider(log);
        builder.WebHost.UseKestrelCore().ConfigureKestrel(kestrel =>
        {
            kestrel.AddServerHeader = false;
            kestrel.ListenAnyIP(settings.Port, listen => listen.Protocols = HttpProtocols.Http2);
        });
        builder.Services.Configure<HostOptions>(host => host.ShutdownTimeout = DrainTimeout);
        builder.Services.AddSingleton(health).AddSingleton(new Carts(store)).AddSingleton(new Rpc(telemetry, log));
        builder.Services.AddGrpc(grpc => grpc.MaxReceiveMessageSize = MaxRequestBytes)
            .AddServiceOptions<Carts>(grpc => grpc.Interceptors.Add<Rpc>());
        app = builder.Build();
        app.MapGrpcService<Carts>();
        app.MapGrpcService<HealthServiceImpl>();
    }

    public async Task Stop()
    {
        log.Info("종료 시작");
        await stopping.CancelAsync();
        await probing;
        SetHealth(ServingStatus.NotServing);
        // 처리 중인 요청을 기다리고, 시간이 지나면 끊는다.
        await app.StopAsync();
        await app.DisposeAsync();
        store.Dispose();
        await telemetry.Shutdown();
        telemetry.Dispose();
        log.Info("종료 완료");
    }

    /// <summary>Redis에 닿는지 주기적으로 확인해 health 상태에 반영한다.</summary>
    private async Task Probe()
    {
        bool? serving = null;
        while (!stopping.IsCancellationRequested)
        {
            var error = await store.Ping();
            if (serving != error is null)
            {
                serving = error is null;
                SetHealth(error is null ? ServingStatus.Serving : ServingStatus.NotServing);
                if (error is null) log.Info("Redis 연결됨");
                else log.Error("Redis 연결 끊김", ("error", error.Message));
            }
            await Task.Delay(ProbeInterval, stopping.Token).ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        }
    }

    private void SetHealth(ServingStatus status)
    {
        health.SetStatus("", status);
        health.SetStatus(ServiceName, status);
    }
}
