// Package web은 상품, 회원, 장바구니, 주문 화면을 제공하는 HTTP 처리기다.
package web

import (
	"bytes"
	"context"
	"errors"
	"html/template"
	"io/fs"
	"log/slog"
	"math"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	frontend "polyglot-shop/frontend"
	cartv1 "polyglot-shop/frontend/internal/genproto/cartv1"
	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
	recommendationv1 "polyglot-shop/frontend/internal/genproto/recommendationv1"
	userv1 "polyglot-shop/frontend/internal/genproto/userv1"
	"polyglot-shop/frontend/internal/telemetry"
)

const (
	pageSize       = 12
	maxQueryRunes  = 100
	maxIDBytes     = 100
	catalogTimeout = 2 * time.Second
	// 요청자가 응답을 기다리지 않고 끊은 경우. 서버 오류로 세지 않는다.
	statusClientClosed = 499
)

// Services는 화면이 부르는 뒤 서비스다.
type Services struct {
	Catalog        catalogv1.ProductCatalogServiceClient
	User           userv1.UserServiceClient
	Cart           cartv1.CartServiceClient
	Order          orderv1.OrderServiceClient
	Recommendation recommendationv1.RecommendationServiceClient
}

type server struct {
	catalog   catalogv1.ProductCatalogServiceClient
	user      userv1.UserServiceClient
	cart      cartv1.CartServiceClient
	order     orderv1.OrderServiceClient
	recommend *recommender
	log       *slog.Logger
	templates map[string]*template.Template
}

// page는 모든 화면에 넘기는 값이다.
type page struct {
	Title string
	Query string
	Data  any
	Next  string // 로그인한 뒤 돌아올 주소. 비우면 render가 현재 화면으로 채운다.
	// 추천 상품. 비어 있으면 영역을 숨긴다. 상품 상세와 장바구니 화면만 쓴다.
	Recommended []*catalogv1.Product

	// render가 채운다.
	Account             account
	LoginURL, SignUpURL string
}

type listData struct {
	Products         []*catalogv1.Product
	Total            int
	Page, Pages      int
	PrevURL, NextURL string
}

type messageData struct {
	Heading, Text string
	RequestID     string
	RetryURL      string // 다시 열 주소
	RetryPost     string // 다시 POST로 보낼 주소
	RetryFields   []field
	// 이어서 볼 화면
	LinkURL, LinkText string
}

type field struct{ Name, Value string }

// New는 전체 HTTP 처리기를 만든다.
func New(svc Services, logger *slog.Logger, p telemetry.Providers) (http.Handler, error) {
	s := &server{catalog: svc.Catalog, user: svc.User, cart: svc.Cart, order: svc.Order,
		recommend: &recommender{client: svc.Recommendation, log: logger},
		log:       logger, templates: map[string]*template.Template{}}
	for _, name := range []string{"list", "detail", "message", "auth", "cart", "checkout", "orders", "order"} {
		t, err := template.New("base.html").Funcs(template.FuncMap{"won": won}).
			ParseFS(frontend.Assets, "templates/base.html", "templates/lines.html", "templates/shelves.html", "templates/"+name+".html")
		if err != nil {
			return nil, err
		}
		s.templates[name] = t
	}
	files, err := fs.Sub(frontend.Assets, "static")
	if err != nil {
		return nil, err
	}
	static, err := s.static(files)
	if err != nil {
		return nil, err
	}

	mux := http.NewServeMux()
	mux.Handle("GET /{$}", http.RedirectHandler("/products", http.StatusFound))
	mux.HandleFunc("GET /products", prefetch(s.list))
	mux.HandleFunc("GET /products/{id}", prefetch(s.detail))
	mux.HandleFunc("GET /signup", s.authForm)
	mux.HandleFunc("POST /signup", s.signUp)
	mux.HandleFunc("GET /login", s.authForm)
	mux.HandleFunc("POST /login", s.logIn)
	mux.HandleFunc("POST /logout", s.logOut)
	mux.HandleFunc("GET /cart", private(s.cartPage))
	mux.HandleFunc("POST /cart/items", private(s.addItem))
	mux.HandleFunc("POST /cart/items/{id}", private(s.setQuantity))
	mux.HandleFunc("GET /checkout", private(s.checkoutPage))
	mux.HandleFunc("POST /orders", private(s.createOrder))
	mux.HandleFunc("GET /orders", private(s.ordersPage))
	mux.HandleFunc("GET /orders/{id}", private(s.orderPage))
	mux.Handle("GET /static/", static)
	mux.HandleFunc("GET "+healthPath, func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok\n")) })
	mux.HandleFunc("/", s.fallback)

	// 다른 출처의 POST는 뒤 서비스를 부르기 전에 막는다.
	csrf := http.NewCrossOriginProtection()
	csrf.SetDenyHandler(http.HandlerFunc(s.crossOrigin))
	return s.middleware(csrf.Handler(s.withAccount(mux)), p), nil
}

func (s *server) list(w http.ResponseWriter, r *http.Request) {
	query := cleanQuery(r.URL.Query().Get("q"))
	if utf8.RuneCountInString(query) > maxQueryRunes {
		s.message(w, r, http.StatusBadRequest, messageData{
			Heading: "검색어가 너무 깁니다", Text: "검색어를 100자 이내로 줄여서 다시 찾아보세요."})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), catalogTimeout)
	defer cancel()

	current := parsePage(r.URL.Query().Get("page"))
	res, err := s.fetch(ctx, query, current)
	if err == nil {
		// 마지막 쪽을 넘어가면 마지막 쪽을 보여준다.
		if last := pageCount(res.GetTotal(), pageSize); current > last {
			current = last
			if res.GetTotal() > 0 {
				res, err = s.fetch(ctx, query, current)
			}
		}
	}
	if err != nil {
		s.catalogError(w, r, err)
		return
	}

	data := listData{Products: res.GetProducts(), Total: int(res.GetTotal()), Page: current, Pages: pageCount(res.GetTotal(), pageSize)}
	if current > 1 {
		data.PrevURL = listURL(query, current-1)
	}
	if current < data.Pages {
		data.NextURL = listURL(query, current+1)
	}
	title := "전체 상품"
	if query != "" {
		title = "‘" + query + "’ 검색 결과"
	}
	s.render(w, r, http.StatusOK, "list", page{Title: title, Query: query, Data: data})
}

func (s *server) fetch(ctx context.Context, query string, page int) (*catalogv1.ListProductsResponse, error) {
	return s.catalog.ListProducts(ctx, &catalogv1.ListProductsRequest{
		Query: query, Limit: pageSize, Offset: int32((page - 1) * pageSize)})
}

func (s *server) detail(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !validProductID(id) {
		s.productNotFound(w, r)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), catalogTimeout)
	defer cancel()
	recommended := make(chan []*catalogv1.Product, 1)
	go func() { recommended <- s.recommend.list(ctx, []string{id}) }()
	p, err := s.catalog.GetProduct(ctx, &catalogv1.GetProductRequest{Id: id})
	switch status.Code(err) {
	case codes.OK:
		s.render(w, r, http.StatusOK, "detail", page{Title: p.GetName(), Data: p, Recommended: <-recommended})
	case codes.NotFound, codes.InvalidArgument:
		s.productNotFound(w, r)
	default:
		s.catalogError(w, r, err)
	}
}

// validProductID가 거르는 값은 저장될 수 없으므로 뒤 서비스에 묻지 않는다.
func validProductID(id string) bool {
	return id != "" && len(id) <= maxIDBytes && utf8.ValidString(id) &&
		!strings.ContainsFunc(id, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) })
}

func (s *server) productNotFound(w http.ResponseWriter, r *http.Request) {
	s.message(w, r, http.StatusNotFound, messageData{
		Heading: "상품을 찾을 수 없습니다", Text: "주소가 잘못됐거나 더 이상 팔지 않는 상품입니다."})
}

func (s *server) fallback(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		s.message(w, r, http.StatusMethodNotAllowed, messageData{
			Heading: "처리할 수 없는 요청입니다", Text: "상품 목록에서 다시 시작해 주세요."})
		return
	}
	s.pageNotFound(w, r)
}

func (s *server) pageNotFound(w http.ResponseWriter, r *http.Request) {
	s.message(w, r, http.StatusNotFound, messageData{
		Heading: "페이지를 찾을 수 없습니다", Text: "주소를 다시 확인하거나 상품 목록에서 찾아보세요."})
}

// catalogError는 자세한 원인은 로그에만 남기고 화면에는 요청 ID를 보여준다.
func (s *server) catalogError(w http.ResponseWriter, r *http.Request, err error) {
	id := requestID(r.Context())
	if clientGone(w, r) {
		return
	}
	s.log.ErrorContext(r.Context(), "catalog request failed",
		"request_id", id, "code", status.Code(err).String(), "error", err.Error())
	s.message(w, r, http.StatusServiceUnavailable, messageData{
		Heading:   "상품 정보를 불러오지 못했습니다",
		Text:      "잠시 후 다시 시도해 주세요. 계속 같은 화면이 나오면 아래 요청 ID를 알려 주세요.",
		RequestID: id, RetryURL: retryURL(r)})
}

// retryURL은 실패한 화면을 다시 여는 주소다. POST는 링크로 다시 보낼 수 없으므로 그 앞의 화면을 돌려준다.
func retryURL(r *http.Request) string {
	switch {
	case r.Method != http.MethodPost:
		return r.URL.RequestURI()
	case r.URL.Path == "/orders":
		return "/checkout"
	}
	return "/cart"
}

// clientGone은 요청자가 이미 연결을 끊었으면 응답을 마치고 true를 돌려준다.
func clientGone(w http.ResponseWriter, r *http.Request) bool {
	if !errors.Is(r.Context().Err(), context.Canceled) {
		return false
	}
	w.WriteHeader(statusClientClosed)
	return true
}

func (s *server) message(w http.ResponseWriter, r *http.Request, code int, d messageData) {
	s.render(w, r, code, "message", page{Title: d.Heading, Data: d})
}

func (s *server) render(w http.ResponseWriter, r *http.Request, code int, name string, p page) {
	if lookUp := stateOf(r.Context()).account; lookUp != nil {
		p.Account = lookUp()
	}
	if p.Next == "" {
		p.Next = defaultNext
		if r.Method == http.MethodGet {
			p.Next = safeNext(r.URL.RequestURI())
		}
	}
	p.LoginURL, p.SignUpURL = authURL("/login", p.Next), authURL("/signup", p.Next)

	var b bytes.Buffer
	if err := s.templates[name].Execute(&b, p); err != nil {
		s.log.ErrorContext(r.Context(), "render failed", "request_id", requestID(r.Context()), "error", err.Error())
		http.Error(w, "화면을 만들지 못했습니다. 요청 ID: "+requestID(r.Context()), http.StatusInternalServerError)
		return
	}
	if p.Account.expired {
		clearSession(w, r)
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if w.Header().Get("Cache-Control") == "" {
		w.Header().Set("Cache-Control", "no-cache")
	}
	w.WriteHeader(code)
	w.Write(b.Bytes())
}

// cleanQuery는 저장소가 처리하지 못하는 깨진 글자와 제어 문자를 없앤다.
func cleanQuery(q string) string {
	q = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, strings.ToValidUTF8(q, "\uFFFD"))
	return strings.TrimSpace(q)
}

func parsePage(v string) int {
	n, err := strconv.Atoi(v)
	if err != nil || n < 1 {
		return 1
	}
	return min(n, math.MaxInt32/pageSize)
}

func pageCount(total int32, size int) int { return max(1, (int(total)+size-1)/size) }

func listURL(query string, page int) string {
	v := url.Values{"page": {strconv.Itoa(page)}}
	if query != "" {
		v.Set("q", query)
	}
	return "/products?" + v.Encode()
}

// won은 12000을 "12,000원"으로 바꾼다.
func won(n int64) string {
	s := strconv.FormatInt(n, 10)
	sign := ""
	if n < 0 {
		sign, s = "-", s[1:]
	}
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return sign + s + "원"
}
