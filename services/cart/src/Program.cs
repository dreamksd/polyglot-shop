// cart는 Redis에 장바구니를 저장하는 gRPC 서비스다.
// `cart healthcheck`는 실행 중인 서비스의 상태를 확인해 종료 코드로 알린다.
using PolyglotShop.Carts;

return args is ["healthcheck"] ? await Healthcheck.Run(Settings.ReadPort()) : await Server.Run();
