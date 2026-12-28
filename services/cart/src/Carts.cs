using System.Text;
using System.Text.RegularExpressions;
using Grpc.Core;
using Shop.Cart.V1;

namespace PolyglotShop.Carts;

/// <summary>요청의 형식을 확인하고 저장소의 결과를 계약의 코드로 바꾼다. 오류 문구에 요청 내용을 넣지 않는다.</summary>
public sealed partial class Carts(CartStore store) : CartService.CartServiceBase
{
    private const int MaxQuantity = 99;
    private const int MaxItems = 50;
    private const int MaxProductIdBytes = 100;

    public override async Task<Cart> GetCart(GetCartRequest request, ServerCallContext context) =>
        ToCart(await store.Get(Owner(request.Owner)));

    public override async Task<Cart> AddItem(AddItemRequest request, ServerCallContext context)
    {
        var key = Owner(request.Owner);
        var item = Item(request.Item);
        return ToCart(await store.Add(key, item.ProductId, item.Quantity));
    }

    public override async Task<Cart> SetItemQuantity(SetItemQuantityRequest request, ServerCallContext context) =>
        ToCart(await store.SetQuantity(Owner(request.Owner), ProductId(request.ProductId), Quantity(request.Quantity, 0)));

    public override async Task<Cart> MergeCart(MergeCartRequest request, ServerCallContext context) =>
        ToCart(await store.Merge(Guest(request.GuestToken), CartKey.User(Uuid(request.UserId, "user_id"))));

    public override async Task<RemoveOrderedItemsResponse> RemoveOrderedItems(RemoveOrderedItemsRequest request, ServerCallContext context)
    {
        var (user, order) = (Uuid(request.UserId, "user_id"), Uuid(request.OrderId, "order_id"));
        if (request.Items.Count is 0 or > MaxItems) throw Invalid($"items는 1~{MaxItems}개여야 합니다");
        await store.RemoveOrdered(user, order, request.Items.Select(Item).ToList());
        return new();
    }

    private static CartKey Owner(Owner? owner) => owner?.OwnerCase switch
    {
        Shop.Cart.V1.Owner.OwnerOneofCase.UserId => CartKey.User(Uuid(owner.UserId, "user_id")),
        Shop.Cart.V1.Owner.OwnerOneofCase.GuestToken => Guest(owner.GuestToken),
        _ => throw Invalid("owner가 없습니다"),
    };

    private static CartKey Guest(string token) =>
        TokenFormat().IsMatch(token) ? CartKey.Guest(token) : throw Invalid("guest_token의 형식이 올바르지 않습니다");

    /// <summary>같은 UUID가 언제나 같은 키가 되도록 소문자로 바꾼다.</summary>
    private static string Uuid(string value, string field) =>
        UuidFormat().IsMatch(value) ? value.ToLowerInvariant() : throw Invalid($"{field}가 UUID가 아닙니다");

    private static Item Item(Item? item)
    {
        if (item is null) throw Invalid("item이 없습니다");
        ProductId(item.ProductId);
        Quantity(item.Quantity, 1);
        return item;
    }

    private static string ProductId(string id) =>
        Encoding.UTF8.GetByteCount(id) is >= 1 and <= MaxProductIdBytes && !id.Any(c => char.IsWhiteSpace(c) || char.IsControl(c))
            ? id
            : throw Invalid($"product_id는 공백과 제어 문자 없이 1~{MaxProductIdBytes}바이트여야 합니다");

    private static int Quantity(int quantity, int min) =>
        quantity >= min && quantity <= MaxQuantity ? quantity : throw Invalid($"quantity는 {min}~{MaxQuantity}이어야 합니다");

    private static Cart ToCart((Outcome Outcome, IReadOnlyList<Item> Items) result) => result.Outcome switch
    {
        Outcome.Ok => ToCart(result.Items),
        Outcome.NotFound => throw Error(StatusCode.NotFound, "장바구니에 없는 상품입니다"),
        Outcome.TooMany => throw Error(StatusCode.FailedPrecondition, $"한 상품은 {MaxQuantity}개까지 담을 수 있습니다"),
        Outcome.TooManyKinds => throw Error(StatusCode.FailedPrecondition, $"상품은 {MaxItems}종류까지 담을 수 있습니다"),
        _ => throw new ArgumentOutOfRangeException(nameof(result)),
    };

    private static Cart ToCart(IReadOnlyList<Item> items) => new() { Items = { items } };

    private static RpcException Invalid(string message) => Error(StatusCode.InvalidArgument, message);
    private static RpcException Error(StatusCode code, string message) => new(new Status(code, message));

    [GeneratedRegex(@"\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z")]
    private static partial Regex UuidFormat();

    // 무작위 32바이트의 base64url
    [GeneratedRegex(@"\A[A-Za-z0-9_-]{43}\z")]
    private static partial Regex TokenFormat();
}
