package web

import (
	"context"
	"crypto/rand"
	"fmt"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
)

const (
	orderPageSize      = 10
	createOrderTimeout = 6 * time.Second
	orderTimeout       = 2 * time.Second
)

var uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$`)

// 운영 이미지의 시간대 설정과 관계없이 한국 시간으로 보여준다.
var seoul = time.FixedZone("KST", 9*60*60)

type checkoutData struct {
	cartData
	IdempotencyKey string
	Changed        bool // 확인한 뒤 가격이나 장바구니가 바뀌었다.
}

type orderData struct {
	ID, URL         string
	Placed, Machine string // 주문 시각. Machine은 time 요소에 쓴다.
	Status          string
	Summary         string
	Lines           []line
	Total           int64
}

type ordersData struct {
	Orders           []orderData
	Page, Pages      int
	PrevURL, NextURL string
}

func (s *server) checkoutPage(w http.ResponseWriter, r *http.Request) {
	userID, ok := s.member(w, r, "/checkout")
	if !ok {
		return
	}
	if s.mergeCart(w, r, userID) != nil {
		if !clientGone(w, r) {
			s.cartUnavailable(w, r)
		}
		return
	}
	s.checkout(w, r, http.StatusOK, userID)
}

// checkout은 현재 장바구니와 새 키로 주문 화면을 만든다. 주문할 수 없는 장바구니면 장바구니 화면으로 보낸다.
func (s *server) checkout(w http.ResponseWriter, r *http.Request, code int, userID string) {
	d, ok := s.loadCart(w, r, userOwner(userID))
	if !ok {
		return
	}
	if len(d.Lines) == 0 || d.Unsold {
		http.Redirect(w, r, "/cart", http.StatusSeeOther)
		return
	}
	s.render(w, r, code, "checkout", page{Title: "주문 확인",
		Data: checkoutData{cartData: d, IdempotencyKey: newUUID(), Changed: code == http.StatusConflict}})
}

func (s *server) createOrder(w http.ResponseWriter, r *http.Request) {
	values, ok := s.readForm(w, r)
	if !ok {
		return
	}
	a := stateOf(r.Context()).account()
	if a.Known && a.UserID == "" {
		http.Redirect(w, r, authURL("/login", "/checkout"), http.StatusSeeOther)
		return
	}
	key := values.Get("idempotency_key")
	total, err := strconv.ParseInt(values.Get("expected_total"), 10, 64)
	if err != nil || total < 0 || !uuidPattern.MatchString(key) {
		s.message(w, r, http.StatusBadRequest, messageData{
			Heading: "주문 정보를 읽지 못했습니다", Text: "주문 화면을 다시 열어 확인해 주세요.",
			LinkURL: "/checkout", LinkText: "주문 화면 열기"})
		return
	}
	// 앞서 같은 화면에서 보낸 주문이 접수되었을 수 있으므로 같은 키로만 다시 시도하게 한다.
	unknown := func() {
		if clientGone(w, r) {
			return
		}
		s.message(w, r, http.StatusServiceUnavailable, messageData{
			Heading:   "주문 결과를 확인하지 못했습니다",
			Text:      "주문이 접수되었는지 주문 내역에서 먼저 확인하세요. 접수되지 않았으면 아래에서 다시 시도할 수 있습니다. 다시 시도해도 주문은 한 번만 접수됩니다.",
			RequestID: requestID(r.Context()), LinkURL: "/orders", LinkText: "주문 내역 보기",
			RetryPost: "/orders", RetryFields: []field{{"idempotency_key", key}, {"expected_total", strconv.FormatInt(total, 10)}}})
	}
	if !a.Known {
		unknown()
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), createOrderTimeout)
	defer cancel()
	o, err := s.order.CreateOrder(ctx, &orderv1.CreateOrderRequest{UserId: a.UserID, IdempotencyKey: key, ExpectedTotalKrw: total})
	switch status.Code(err) {
	case codes.OK:
		http.Redirect(w, r, orderURL(o.GetId()), http.StatusSeeOther)
	case codes.Aborted:
		s.checkout(w, r, http.StatusConflict, a.UserID)
	case codes.FailedPrecondition:
		http.Redirect(w, r, "/cart", http.StatusSeeOther)
	default:
		if r.Context().Err() == nil {
			s.logCallError(r.Context(), "order creation failed", err)
		}
		unknown()
	}
}

func (s *server) ordersPage(w http.ResponseWriter, r *http.Request) {
	userID, ok := s.member(w, r, r.URL.RequestURI())
	if !ok {
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), orderTimeout)
	defer cancel()
	fetch := func(page int) (*orderv1.ListOrdersResponse, error) {
		return s.order.ListOrders(ctx, &orderv1.ListOrdersRequest{
			UserId: userID, Limit: orderPageSize, Offset: int32((page - 1) * orderPageSize)})
	}
	current := parsePage(r.URL.Query().Get("page"))
	res, err := fetch(current)
	if err == nil {
		// 마지막 쪽을 넘어가면 마지막 쪽을 보여준다.
		if last := pageCount(res.GetTotal(), orderPageSize); current > last {
			current = last
			res, err = fetch(current)
		}
	}
	if err != nil {
		s.orderError(w, r, err)
		return
	}
	d := ordersData{Page: current, Pages: pageCount(res.GetTotal(), orderPageSize)}
	for _, o := range res.GetOrders() {
		d.Orders = append(d.Orders, viewOrder(o))
	}
	if current > 1 {
		d.PrevURL = "/orders?page=" + strconv.Itoa(current-1)
	}
	if current < d.Pages {
		d.NextURL = "/orders?page=" + strconv.Itoa(current+1)
	}
	s.render(w, r, http.StatusOK, "orders", page{Title: "주문 내역", Data: d})
}

func (s *server) orderPage(w http.ResponseWriter, r *http.Request) {
	userID, ok := s.member(w, r, r.URL.RequestURI())
	if !ok {
		return
	}
	id := r.PathValue("id")
	if !uuidPattern.MatchString(id) {
		s.orderNotFound(w, r)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), orderTimeout)
	defer cancel()
	o, err := s.order.GetOrder(ctx, &orderv1.GetOrderRequest{UserId: userID, OrderId: id})
	switch status.Code(err) {
	case codes.OK:
		s.render(w, r, http.StatusOK, "order", page{Title: "주문 상세", Data: viewOrder(o),
			Crumbs: []crumb{{"주문 내역", "/orders"}, {Name: "주문 상세"}}})
	case codes.NotFound, codes.InvalidArgument:
		s.orderNotFound(w, r)
	default:
		s.orderError(w, r, err)
	}
}

func (s *server) orderNotFound(w http.ResponseWriter, r *http.Request) {
	s.message(w, r, http.StatusNotFound, messageData{
		Heading: "주문을 찾을 수 없습니다", Text: "주소를 다시 확인하거나 주문 내역에서 찾아보세요.",
		LinkURL: "/orders", LinkText: "주문 내역 보기"})
}

func (s *server) orderError(w http.ResponseWriter, r *http.Request, err error) {
	if clientGone(w, r) {
		return
	}
	s.logCallError(r.Context(), "order request failed", err)
	s.unavailable(w, r, "주문 내역을 불러오지 못했습니다", "잠시 후 다시 시도해 주세요.")
}

func viewOrder(o *orderv1.Order) orderData {
	at := time.Unix(o.GetCreatedAtUnix(), 0).In(seoul)
	d := orderData{ID: o.GetId(), URL: orderURL(o.GetId()), Total: o.GetTotalKrw(), Status: "확인 중",
		Placed: at.Format("2006년 1월 2일 15:04"), Machine: at.Format(time.RFC3339)}
	if o.GetStatus() == orderv1.OrderStatus_ORDER_STATUS_PLACED {
		d.Status = "주문 접수"
	}
	for _, i := range o.GetItems() {
		d.Lines = append(d.Lines, line{ID: i.GetProductId(), Name: i.GetName(), Quantity: i.GetQuantity(),
			Price: i.GetUnitPriceKrw(), Subtotal: i.GetUnitPriceKrw() * int64(i.GetQuantity())})
	}
	if n := len(d.Lines); n > 0 {
		d.Summary = d.Lines[0].Name
		if n > 1 {
			d.Summary += fmt.Sprintf(" 외 %d종", n-1)
		}
	}
	return d
}

func orderURL(id string) string { return "/orders/" + url.PathEscape(id) }

// newUUID는 무작위 UUID(버전 4)다.
func newUUID() string {
	b := make([]byte, 16)
	rand.Read(b)
	b[6], b[8] = b[6]&0x0f|0x40, b[8]&0x3f|0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}
