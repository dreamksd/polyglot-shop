package web

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"net/http"
	"net/url"
	"strconv"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
)

const (
	cartCookie      = "cart"
	cartCookieLife  = 7 * 24 * time.Hour
	cartTokenBytes  = 32
	cartTimeout     = time.Second
	maxItemQuantity = 99
)

// line은 장바구니와 주문 화면의 상품 한 줄이다.
type line struct {
	ID, Name        string
	URL, ImagePath  string
	Action          string // 수량을 바꿀 주소
	Price, Subtotal int64
	Quantity        int32
	Unsold          bool // catalog에 없는 상품
}

type cartData struct {
	Lines  []line
	Total  int64 // 판매하지 않는 상품은 뺀 합계
	Unsold bool
}

// private는 장바구니와 주문 화면을 브라우저나 중간 서버에 남기지 않는다.
func private(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		next(w, r)
	}
}

// guestToken은 비회원 장바구니 토큰이다. 없거나 형식이 틀리면 빈 값이다.
func guestToken(r *http.Request) string {
	c, err := r.Cookie(cartCookie)
	if err != nil || len(c.Value) != base64.RawURLEncoding.EncodedLen(cartTokenBytes) {
		return ""
	}
	if _, err := base64.RawURLEncoding.Strict().DecodeString(c.Value); err != nil {
		return ""
	}
	return c.Value
}

func newGuestToken() string {
	b := make([]byte, cartTokenBytes)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

func userOwner(id string) *cartv1.Owner {
	return &cartv1.Owner{Owner: &cartv1.Owner_UserId{UserId: id}}
}

func guestOwner(token string) *cartv1.Owner {
	return &cartv1.Owner{Owner: &cartv1.Owner_GuestToken{GuestToken: token}}
}

// mergeCart는 비회원 장바구니를 회원 것에 합치고 쿠키를 지운다. 합칠 것이 없어도 성공이다.
func (s *server) mergeCart(w http.ResponseWriter, r *http.Request, userID string) error {
	token := guestToken(r)
	if token == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(r.Context(), cartTimeout)
	defer cancel()
	if _, err := s.cart.MergeCart(ctx, &cartv1.MergeCartRequest{GuestToken: token, UserId: userID}); err != nil {
		if r.Context().Err() == nil {
			s.logCallError(r.Context(), "cart merge failed", err)
		}
		return err
	}
	clearCookie(w, r, cartCookie)
	return nil
}

// knownAccount는 로그인 여부를 돌려준다. 알 수 없으면 비회원으로 여기지 않고 안내 화면을 보낸 뒤 false를 돌려준다.
func (s *server) knownAccount(w http.ResponseWriter, r *http.Request) (account, bool) {
	a := stateOf(r.Context()).account()
	if !a.Known {
		if !clientGone(w, r) {
			s.unavailable(w, r, "로그인 상태를 확인하지 못했습니다", "잠시 후 다시 시도해 주세요.")
		}
		return account{}, false
	}
	return a, true
}

// member는 로그인한 사용자의 ID다. 로그인하지 않았으면 next로 돌아오는 로그인 화면으로 보내고 false를 돌려준다.
func (s *server) member(w http.ResponseWriter, r *http.Request, next string) (string, bool) {
	a, ok := s.knownAccount(w, r)
	if !ok {
		return "", false
	}
	if a.UserID == "" {
		http.Redirect(w, r, authURL("/login", safeNext(next)), http.StatusSeeOther)
		return "", false
	}
	return a.UserID, true
}

// cartOwner는 이 요청이 볼 장바구니의 주인이다. 담은 적 없는 비회원은 nil이다.
// 로그인할 때 합치지 못한 비회원 장바구니가 있으면 먼저 합친다.
func (s *server) cartOwner(w http.ResponseWriter, r *http.Request) (*cartv1.Owner, bool) {
	a, ok := s.knownAccount(w, r)
	if !ok {
		return nil, false
	}
	if a.UserID != "" {
		if s.mergeCart(w, r, a.UserID) != nil {
			if !clientGone(w, r) {
				s.cartUnavailable(w, r)
			}
			return nil, false
		}
		return userOwner(a.UserID), true
	}
	if token := guestToken(r); token != "" {
		return guestOwner(token), true
	}
	return nil, true
}

// extendGuestCookie는 비회원이 장바구니를 바꿀 때마다 쿠키의 만료를 늘린다.
func extendGuestCookie(w http.ResponseWriter, r *http.Request, owner *cartv1.Owner) {
	if token := owner.GetGuestToken(); token != "" {
		setCookie(w, r, cartCookie, token, time.Now().Add(cartCookieLife))
	}
}

// loadCart는 장바구니에 현재 상품 정보와 가격을 붙인다. 실패하면 안내 화면을 보내고 false를 돌려준다.
func (s *server) loadCart(w http.ResponseWriter, r *http.Request, owner *cartv1.Owner) (cartData, bool) {
	var d cartData
	ctx, cancel := context.WithTimeout(r.Context(), cartTimeout)
	defer cancel()
	cart, err := s.cart.GetCart(ctx, &cartv1.GetCartRequest{Owner: owner})
	if err != nil {
		s.cartError(w, r, "cart request failed", err)
		return d, false
	}
	if len(cart.GetItems()) == 0 {
		return d, true
	}

	var ids []string
	for _, item := range cart.GetItems() {
		ids = append(ids, item.GetProductId())
	}
	ctx, cancel = context.WithTimeout(r.Context(), catalogTimeout)
	defer cancel()
	res, err := s.catalog.BatchGetProducts(ctx, &catalogv1.BatchGetProductsRequest{Ids: ids})
	if err != nil {
		s.catalogError(w, r, err)
		return d, false
	}
	products := map[string]*catalogv1.Product{}
	for _, p := range res.GetProducts() {
		products[p.GetId()] = p
	}
	for _, item := range cart.GetItems() {
		id := item.GetProductId()
		l := line{ID: id, Name: "판매하지 않는 상품", Quantity: item.GetQuantity(), Action: "/cart/items/" + url.PathEscape(id)}
		if p := products[id]; p != nil {
			l.Name, l.ImagePath, l.URL = p.GetName(), p.GetImagePath(), "/products/"+url.PathEscape(id)
			l.Price, l.Subtotal = p.GetPriceKrw(), p.GetPriceKrw()*int64(item.GetQuantity())
			d.Total += l.Subtotal
		} else {
			l.Unsold, d.Unsold = true, true
		}
		d.Lines = append(d.Lines, l)
	}
	return d, true
}

func (s *server) cartPage(w http.ResponseWriter, r *http.Request) {
	owner, ok := s.cartOwner(w, r)
	if !ok {
		return
	}
	var d cartData
	if owner != nil {
		if d, ok = s.loadCart(w, r, owner); !ok {
			return
		}
	}
	var ids []string
	for _, l := range d.Lines {
		ids = append(ids, l.ID)
	}
	s.render(w, r, http.StatusOK, "cart", page{Title: "장바구니", Data: d, Recommended: s.recommend.list(r.Context(), ids)})
}

func (s *server) addItem(w http.ResponseWriter, r *http.Request) {
	values, ok := s.readForm(w, r)
	if !ok {
		return
	}
	id := values.Get("product_id")
	if !validProductID(id) {
		s.productNotFound(w, r)
		return
	}
	quantity, ok := s.quantity(w, r, values, 1, "/products/"+url.PathEscape(id), "상품으로 돌아가기")
	if !ok {
		return
	}
	owner, ok := s.cartOwner(w, r)
	if !ok {
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), catalogTimeout)
	defer cancel()
	_, err := s.catalog.GetProduct(ctx, &catalogv1.GetProductRequest{Id: id})
	switch status.Code(err) {
	case codes.OK:
	case codes.NotFound, codes.InvalidArgument:
		s.productNotFound(w, r)
		return
	default:
		s.catalogError(w, r, err)
		return
	}

	if owner == nil {
		owner = guestOwner(newGuestToken())
	}
	ctx, cancel = context.WithTimeout(r.Context(), cartTimeout)
	defer cancel()
	_, err = s.cart.AddItem(ctx, &cartv1.AddItemRequest{Owner: owner, Item: &cartv1.Item{ProductId: id, Quantity: quantity}})
	switch status.Code(err) {
	case codes.OK:
		extendGuestCookie(w, r, owner)
		http.Redirect(w, r, "/cart", http.StatusSeeOther)
	case codes.FailedPrecondition:
		s.message(w, r, http.StatusConflict, messageData{
			Heading: "더 담을 수 없습니다",
			Text:    "한 상품은 99개까지, 장바구니에는 50종류까지 담을 수 있습니다. 담아 둔 상품은 그대로입니다.",
			LinkURL: "/cart", LinkText: "장바구니 보기"})
	default:
		if clientGone(w, r) {
			return
		}
		s.logCallError(r.Context(), "cart add failed", err)
		// 답을 받지 못했을 뿐 담겼을 수 있다. 다시 담으면 수량이 더해지므로 먼저 확인하게 한다.
		s.message(w, r, http.StatusServiceUnavailable, messageData{
			Heading: "장바구니에 담지 못했습니다", Text: "잠시 후 장바구니를 열어 담겼는지 먼저 확인한 뒤 다시 담아 주세요.",
			RequestID: requestID(r.Context()), LinkURL: "/cart", LinkText: "장바구니 보기"})
	}
}

func (s *server) setQuantity(w http.ResponseWriter, r *http.Request) {
	values, ok := s.readForm(w, r)
	if !ok {
		return
	}
	id := r.PathValue("id")
	if !validProductID(id) {
		s.productNotFound(w, r)
		return
	}
	quantity, ok := s.quantity(w, r, values, 0, "/cart", "장바구니로 돌아가기")
	if !ok {
		return
	}
	a, ok := s.knownAccount(w, r)
	if !ok {
		return
	}
	owner := userOwner(a.UserID)
	if a.UserID == "" {
		token := guestToken(r)
		if token == "" { // 담은 적이 없다.
			if quantity > 0 {
				s.notInCart(w, r)
			} else {
				http.Redirect(w, r, "/cart", http.StatusSeeOther)
			}
			return
		}
		owner = guestOwner(token)
	}

	ctx, cancel := context.WithTimeout(r.Context(), cartTimeout)
	defer cancel()
	_, err := s.cart.SetItemQuantity(ctx, &cartv1.SetItemQuantityRequest{Owner: owner, ProductId: id, Quantity: quantity})
	switch status.Code(err) {
	case codes.OK:
		extendGuestCookie(w, r, owner)
		http.Redirect(w, r, "/cart", http.StatusSeeOther)
	case codes.NotFound:
		s.notInCart(w, r)
	default:
		s.cartError(w, r, "cart update failed", err)
	}
}

// quantity는 입력한 수량을 읽는다. 범위를 벗어나면 안내 화면을 보내고 false를 돌려준다.
func (s *server) quantity(w http.ResponseWriter, r *http.Request, values url.Values, least int, backURL, backText string) (int32, bool) {
	n, err := strconv.Atoi(values.Get("quantity"))
	if err != nil || n < least || n > maxItemQuantity {
		s.message(w, r, http.StatusBadRequest, messageData{
			Heading: "수량을 다시 확인해 주세요", Text: "수량은 1부터 99까지의 숫자로 입력해 주세요.",
			LinkURL: backURL, LinkText: backText})
		return 0, false
	}
	return int32(n), true
}

func (s *server) notInCart(w http.ResponseWriter, r *http.Request) {
	s.message(w, r, http.StatusNotFound, messageData{
		Heading: "장바구니에 없는 상품입니다", Text: "다른 화면에서 이미 뺐거나 주문한 상품일 수 있습니다.",
		LinkURL: "/cart", LinkText: "장바구니 보기"})
}

func (s *server) cartError(w http.ResponseWriter, r *http.Request, msg string, err error) {
	if clientGone(w, r) {
		return
	}
	s.logCallError(r.Context(), msg, err)
	s.cartUnavailable(w, r)
}

func (s *server) cartUnavailable(w http.ResponseWriter, r *http.Request) {
	s.unavailable(w, r, "장바구니를 불러오지 못했습니다", "담아 둔 상품은 그대로 있습니다. 잠시 후 다시 시도해 주세요.")
}

// unavailable은 뒤 서비스가 답하지 않을 때의 안내 화면이다. 원인은 부르는 쪽이 로그에 남긴다.
func (s *server) unavailable(w http.ResponseWriter, r *http.Request, heading, text string) {
	s.message(w, r, http.StatusServiceUnavailable, messageData{
		Heading: heading, Text: text + " 계속 같은 화면이 나오면 아래 요청 ID를 알려 주세요.",
		RequestID: requestID(r.Context()), RetryURL: retryURL(r)})
}
