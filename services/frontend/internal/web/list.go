package web

import (
	"context"
	"log/slog"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"google.golang.org/grpc/status"

	catalogv1 "polyglot-shop/frontend/internal/genproto/catalogv1"
	orderv1 "polyglot-shop/frontend/internal/genproto/orderv1"
)

const (
	allProducts      = "전체 상품"
	popularCount     = 100
	popularTimeout   = 300 * time.Millisecond
	popularKeep      = 60 * time.Second
	popularKeepError = 10 * time.Second
)

type priceBand struct {
	key, name string
	min, max  int64 // 0이면 제한 없음
}

var priceBands = []priceBand{
	{"under-20000", "2만원 이하", 0, 20000},
	{"20000-30000", "2만원~3만원", 20001, 29999},
	{"over-30000", "3만원 이상", 30000, 0},
}

var sorts = []struct {
	key, name string
	order     catalogv1.ProductSort
}{
	{"", "인기순", catalogv1.ProductSort_PRODUCT_SORT_POPULAR},
	{"price-asc", "낮은가격순", catalogv1.ProductSort_PRODUCT_SORT_PRICE_ASC},
	{"price-desc", "높은가격순", catalogv1.ProductSort_PRODUCT_SORT_PRICE_DESC},
}

// filter는 목록 주소에 담긴 조건이다. 빈 값은 조건이 없다는 뜻이다.
type filter struct {
	query, category, brand, price, sort string
	page                                int
}

// choice는 고를 수 있는 조건, 정렬, 메뉴 하나다.
type choice struct {
	Name, URL string
	Count     int32
	On        bool // 지금 고른 값
}

type listData struct {
	Products           []*catalogv1.Product
	Total              int32
	Subject, Kind      string // 제목. 예: ‘주방’ 상품
	All                choice
	Categories, Brands []choice
	Prices, Sorts      []choice
	Applied            []choice // 고른 조건. 누르면 풀린다.
	Page, Pages        int
	PrevURL, NextURL   string
}

func parseFilter(v url.Values) filter {
	f := filter{query: cleanQuery(v.Get("q")), category: cleanName(v.Get("category")), brand: cleanName(v.Get("brand")),
		page: parsePage(v.Get("page"))}
	for _, b := range priceBands {
		if b.key == v.Get("price") {
			f.price = b.key
		}
	}
	for _, o := range sorts {
		if o.key == v.Get("sort") {
			f.sort = o.key
		}
	}
	return f
}

// cleanName은 catalog가 받지 않는 긴 이름을 없는 것으로 본다.
func cleanName(name string) string {
	name = cleanQuery(name)
	if utf8.RuneCountInString(name) > maxQueryRunes {
		return ""
	}
	return name
}

func (f filter) url() string {
	v := url.Values{}
	for name, value := range map[string]string{"q": f.query, "category": f.category, "brand": f.brand, "price": f.price, "sort": f.sort} {
		if value != "" {
			v.Set(name, value)
		}
	}
	if f.page > 0 {
		v.Set("page", strconv.Itoa(f.page))
	}
	if len(v) == 0 {
		return "/products"
	}
	return "/products?" + v.Encode()
}

// with는 일부만 바꾼 첫 쪽의 주소다.
func (f filter) with(change func(*filter)) string {
	f.page = 0
	change(&f)
	return f.url()
}

func (f filter) at(page int) string { f.page = page; return f.url() }

// toggle은 이미 고른 값을 다시 고르면 푼다.
func toggle(current *string, value string) {
	if *current == value {
		value = ""
	}
	*current = value
}

func (f filter) byCategory(name string) string {
	return f.with(func(f *filter) { toggle(&f.category, name) })
}
func (f filter) byBrand(name string) string {
	return f.with(func(f *filter) { toggle(&f.brand, name) })
}
func (f filter) byPrice(key string) string {
	return f.with(func(f *filter) { toggle(&f.price, key) })
}

func categoryURL(name string) string { return filter{category: name}.url() }

func menu(current string) []choice {
	out := []choice{{Name: allProducts, URL: "/products"}}
	for _, name := range []string{"주방", "인테리어", "패션", "문구"} {
		out = append(out, choice{Name: name, URL: categoryURL(name)})
	}
	for i := range out {
		out[i].On = out[i].Name == current
	}
	return out
}

func (s *server) list(w http.ResponseWriter, r *http.Request) {
	f := parseFilter(r.URL.Query())
	if utf8.RuneCountInString(f.query) > maxQueryRunes {
		s.message(w, r, http.StatusBadRequest, messageData{
			Heading: "검색어가 너무 깁니다", Text: "검색어를 100자 이내로 줄여서 다시 찾아보세요."})
		return
	}
	req := &catalogv1.ListProductsRequest{Query: f.query, Category: f.category, Brand: f.brand, Limit: pageSize}
	for _, b := range priceBands {
		if b.key == f.price {
			req.MinPriceKrw, req.MaxPriceKrw = b.min, b.max
		}
	}
	for _, o := range sorts {
		if o.key == f.sort {
			req.Sort = o.order
		}
	}
	if req.Sort == catalogv1.ProductSort_PRODUCT_SORT_POPULAR {
		req.PopularIds = s.popular.list(r.Context())
	}

	ctx, cancel := context.WithTimeout(r.Context(), catalogTimeout)
	defer cancel()
	fetch := func() (*catalogv1.ListProductsResponse, error) {
		req.Offset = int32((f.page - 1) * pageSize)
		return s.catalog.ListProducts(ctx, req)
	}
	res, err := fetch()
	if err == nil {
		// 마지막 쪽을 넘어가면 마지막 쪽을 보여준다.
		if last := pageCount(res.GetTotal(), pageSize); f.page > last {
			f.page = last
			if res.GetTotal() > 0 {
				res, err = fetch()
			}
		}
	}
	if err != nil {
		s.catalogError(w, r, err)
		return
	}

	d := viewList(f, res)
	title := d.Kind
	if d.Subject != "" {
		title = "‘" + d.Subject + "’ " + d.Kind
	}
	p := page{Title: title, Query: f.query, Data: d, Menu: f.category}
	switch {
	case f.query != "":
		p.Crumbs = []crumb{{Name: "검색"}}
	case f.category != "":
		p.Crumbs = []crumb{{Name: f.category}}
	default:
		p.Menu, p.Crumbs = allProducts, []crumb{{Name: allProducts}}
	}
	s.render(w, r, http.StatusOK, "list", p)
}

func viewList(f filter, res *catalogv1.ListProductsResponse) listData {
	d := listData{Products: res.GetProducts(), Total: res.GetTotal(), Page: f.page, Pages: pageCount(res.GetTotal(), pageSize),
		Categories: choices(res.GetCategories(), f.category, f.byCategory),
		Brands:     choices(res.GetBrands(), f.brand, f.byBrand),
		All: choice{Name: "전체", On: f.category == "" && f.brand == "" && f.price == "",
			URL: f.with(func(f *filter) { f.category, f.brand, f.price = "", "", "" })}}
	for _, b := range priceBands {
		d.Prices = append(d.Prices, choice{Name: b.name, URL: f.byPrice(b.key), On: b.key == f.price})
	}
	for _, o := range sorts {
		d.Sorts = append(d.Sorts, choice{Name: o.name, URL: f.with(func(f *filter) { f.sort = o.key }), On: o.key == f.sort})
	}
	var names []string
	for _, group := range [][]choice{d.Categories, d.Brands, d.Prices} {
		for _, c := range group {
			if c.On {
				d.Applied = append(d.Applied, c)
				names = append(names, c.Name)
			}
		}
	}
	switch {
	case f.query != "":
		d.Subject, d.Kind = f.query, "검색 결과"
	case names != nil:
		d.Subject, d.Kind = strings.Join(names, " · "), "상품"
	default:
		d.Kind = allProducts
	}
	if f.page > 1 {
		d.PrevURL = f.at(f.page - 1)
	}
	if f.page < d.Pages {
		d.NextURL = f.at(f.page + 1)
	}
	return d
}

// choices는 고른 값의 상품이 없어 목록에서 빠져도 풀 수 있게 끝에 넣는다.
func choices(facets []*catalogv1.Facet, current string, link func(string) string) []choice {
	var out []choice
	missing := current != ""
	for _, x := range facets {
		on := x.GetName() == current
		missing = missing && !on
		out = append(out, choice{Name: x.GetName(), URL: link(x.GetName()), Count: x.GetCount(), On: on})
	}
	if missing {
		out = append(out, choice{Name: current, URL: link(current), On: true})
	}
	return out
}

// bestSellers는 많이 팔린 상품의 순서를 기억한다. 조회에 실패하면 비어 있고, 인기순은 id 순서가 된다.
type bestSellers struct {
	client orderv1.OrderServiceClient
	log    *slog.Logger

	mu    sync.Mutex // 조회하는 동안에도 잡아 두어 동시에 온 요청이 한 번만 묻는다.
	ids   []string
	until time.Time
}

func (c *bestSellers) list(ctx context.Context) []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	if time.Now().Before(c.until) {
		return c.ids
	}
	// 다음 요청도 쓰는 값이므로 요청자가 끊어도 끝까지 조회한다.
	call, cancel := context.WithTimeout(context.WithoutCancel(ctx), popularTimeout)
	defer cancel()
	res, err := c.client.ListBestSellers(call, &orderv1.ListBestSellersRequest{Limit: popularCount})
	keep := popularKeep
	if err != nil {
		keep = popularKeepError
		c.log.WarnContext(ctx, "best sellers request failed", "request_id", requestID(ctx), "code", status.Code(err).String())
	}
	// 하나라도 잘못된 id가 있으면 catalog가 목록 전체를 거절하므로 미리 거른다.
	ids := slices.DeleteFunc(slices.Clone(res.GetProductIds()), func(id string) bool { return !validProductID(id) })
	c.ids, c.until = ids[:min(popularCount, len(ids))], time.Now().Add(keep)
	return c.ids
}
