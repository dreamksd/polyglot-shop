package web_test

import (
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	"polyglot-shop/frontend/internal/fakecatalog"
)

const (
	testEmail    = "shopper@test.invalid"
	testPassword = "비밀 pass-9271"
	badLogin     = "이메일 또는 비밀번호가 올바르지 않습니다"
)

func (e *env) post(path string, form url.Values, header ...string) response {
	e.t.Helper()
	return e.send("POST", path, form.Encode(), append([]string{"Content-Type", "application/x-www-form-urlencoded"}, header...)...)
}

func credentials(email, password string) url.Values {
	return url.Values{"email": {email}, "password": {password}}
}

// sessionCookie는 응답이 준 session 쿠키다. 없으면 nil.
func sessionCookie(r response) *http.Cookie {
	for _, c := range (&http.Response{Header: r.header}).Cookies() {
		if c.Name == "session" {
			return c
		}
	}
	return nil
}

// signUp은 테스트 계정을 만들고 요청에 붙일 Cookie 값을 돌려준다.
func (e *env) signUp() string {
	e.t.Helper()
	r := e.post("/signup", credentials(testEmail, testPassword))
	wantRedirect(e.t, r, "/products")
	c := sessionCookie(r)
	if c == nil {
		e.t.Fatal("세션 쿠키가 없다")
	}
	return "session=" + c.Value
}

func wantRedirect(t *testing.T, r response, to string) {
	t.Helper()
	wantStatus(t, r, 303)
	if got := r.header.Get("Location"); got != to {
		t.Errorf("Location = %q, want %q", got, to)
	}
}

func wantNoBody(t *testing.T, r response, parts ...string) {
	t.Helper()
	for _, p := range parts {
		if strings.Contains(r.body, p) {
			t.Errorf("본문에 %q가 있다\n%s", p, r.body)
		}
	}
}

func wantCleared(t *testing.T, r response) {
	t.Helper()
	if c := sessionCookie(r); c == nil || c.Value != "" || c.MaxAge >= 0 || c.Path != "/" {
		t.Errorf("쿠키를 지우지 않았다: %v", c)
	}
}

func TestAuthForms(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	r := e.get("/signup")
	wantStatus(t, r, 200)
	wantBody(t, r, "<h1>회원가입</h1>", `method="post" action="/signup"`, `<label for="email">`, `<label for="password">`,
		`autocomplete="email"`, `autocomplete="new-password"`, `aria-describedby="password-hint"`, `id="password-hint"`)
	r = e.get("/login?next=" + url.QueryEscape("/products?q=컵&page=2"))
	wantStatus(t, r, 200)
	wantBody(t, r, "<h1>로그인</h1>", `method="post" action="/login"`, `autocomplete="email"`, `autocomplete="current-password"`,
		`name="next" value="/products?q=컵&amp;page=2"`, `href="/signup?next=%2Fproducts%3Fq%3D`)
	wantNoBody(t, r, "<script", "onpaste")
	if e.user.Calls() != 0 {
		t.Error("쿠키가 없는데 user를 불렀다")
	}
}

func TestSignUpLogOutLogIn(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	out := e.get("/products?q=" + url.QueryEscape("머그"))
	wantBody(t, out, ">로그인</a>", ">회원가입</a>", `href="/login?next=%2Fproducts%3Fq%3D`)
	wantNoBody(t, out, "로그아웃")

	for name, header := range map[string][]string{"http": {"X-Forwarded-Proto", "http"}, "https": {"X-Forwarded-Proto", "https"}} {
		form := credentials(name+testEmail, testPassword)
		form.Set("next", "/products/mug-white")
		var last string
		for _, path := range []string{"/signup", "/login"} {
			r := e.post(path, form, header...)
			wantRedirect(t, r, "/products/mug-white")
			c := sessionCookie(r)
			if c == nil || c.Value == "" || c.Value == last {
				t.Fatalf("%s %s: 새 쿠키가 없다", name, path)
			}
			last = c.Value
			if !c.HttpOnly || c.SameSite != http.SameSiteLaxMode || c.Path != "/" || c.Domain != "" || c.Secure != (name == "https") {
				t.Errorf("%s %s: 쿠키 속성 %s", name, path, r.header.Get("Set-Cookie"))
			}
			if d := time.Until(c.Expires) - 7*24*time.Hour; d < -time.Minute || d > time.Minute {
				t.Errorf("%s %s: 만료 %s", name, path, c.Expires)
			}
		}

		cookie := "session=" + last
		in := e.do("GET", "/products", "Cookie", cookie)
		wantStatus(t, in, 200)
		wantBody(t, in, name+testEmail, `method="post" action="/logout"`, "로그아웃")
		wantNoBody(t, in, "회원가입", ">로그인<")

		r := e.do("POST", "/logout", append([]string{"Cookie", cookie}, header...)...)
		wantRedirect(t, r, "/products")
		wantCleared(t, r)
		if sessionCookie(r).Secure != (name == "https") {
			t.Error("지우는 쿠키의 Secure가 다르다")
		}

		old := e.do("GET", "/products", "Cookie", cookie)
		wantStatus(t, old, 200)
		wantBody(t, old, ">로그인</a>")
		wantCleared(t, old) // UNAUTHENTICATED
	}

	before := e.user.Calls()
	wantRedirect(t, e.do("POST", "/logout"), "/products")
	if e.user.Calls() != before {
		t.Error("쿠키가 없는데 user를 불렀다")
	}
}

func TestFormsRedirectWhenLoggedIn(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	cookie := e.signUp()
	for _, path := range []string{"/signup", "/login"} {
		wantRedirect(t, e.do("GET", path, "Cookie", cookie), "/products")
		wantRedirect(t, e.do("GET", path+"?next=/products/x", "Cookie", cookie), "/products/x")
		r := e.do("GET", path, "Cookie", "session=unknown")
		wantStatus(t, r, 200)
		wantCleared(t, r)
	}
	e.users.Stop()
	r := e.do("GET", "/login", "Cookie", cookie)
	wantStatus(t, r, 200)
	if sessionCookie(r) != nil {
		t.Error("user가 멈췄는데 쿠키를 바꿨다")
	}
}

func TestInvalidInput(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	check := func(path string, form url.Values, parts ...string) {
		t.Helper()
		r := e.post(path, form)
		wantStatus(t, r, 400)
		wantBody(t, r, append(parts, `aria-invalid="true"`)...)
		if sessionCookie(r) != nil {
			t.Error("실패했는데 쿠키를 줬다")
		}
		if p := form.Get("password"); p != "" {
			wantNoBody(t, r, p)
		}
	}
	for _, path := range []string{"/signup", "/login"} {
		for _, email := range []string{"", "no-at.test.invalid", "a@b", "@test.invalid", "a b@test.invalid", "a\x00@test.invalid",
			"\xff@test.invalid", strings.Repeat("a", 242) + "@test.invalid"} {
			check(path, credentials(email, testPassword), `id="email-error"`, `aria-describedby="email-error"`)
		}
		check(path, credentials(testEmail, ""), `id="password-error"`, `value="`+testEmail+`"`)
		check(path, credentials(testEmail, "\xffsecret-9271"), `id="password-error"`)
	}
	check("/signup", credentials(testEmail, "짧은비밀번호칠"), `aria-describedby="password-hint password-error"`)
	if e.user.Calls() != 0 {
		t.Error("형식이 틀렸는데 user를 불렀다")
	}
	// 화면이 걸러 내지 못한 값은 user의 INVALID_ARGUMENT로 알게 된다.
	check("/signup", credentials(testEmail, strings.Repeat("q", 129)), `id="form-error"`, `value="`+testEmail+`"`)
	// 앞뒤 공백은 오류가 아니다.
	wantRedirect(t, e.post("/signup", credentials("  "+strings.Repeat("a", 241)+"@test.invalid ", testPassword)), "/products")
}

func TestRejectedCredentials(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	e.signUp()
	check := func(path, email, password string, code int, parts ...string) string {
		t.Helper()
		r := e.post(path, credentials(email, password))
		wantStatus(t, r, code)
		wantBody(t, r, append(parts, `value="`+email+`"`)...)
		wantNoBody(t, r, password, "secret detail")
		if sessionCookie(r) != nil {
			t.Error("실패했는데 쿠키를 줬다")
		}
		return strings.ReplaceAll(r.body, email, "")
	}
	wrong := check("/login", testEmail, "wrong-9271", 401, badLogin, `aria-describedby="form-error"`)
	if none := check("/login", "none@test.invalid", "wrong-9271", 401, badLogin); none != wrong {
		t.Error("없는 이메일과 틀린 비밀번호의 화면이 다르다")
	}
	check("/signup", testEmail, testPassword, 409, "이미 가입한 이메일", `aria-describedby="email-error"`)

	e.user.SetError(status.Error(codes.ResourceExhausted, "secret detail"))
	for _, path := range []string{"/signup", "/login"} {
		check(path, testEmail, testPassword, 429, "시도가 너무 많습니다")
	}
	for _, code := range []codes.Code{codes.Internal, codes.Unavailable} {
		e.user.SetError(status.Error(code, "secret detail"))
		for _, path := range []string{"/signup", "/login"} {
			check(path, testEmail, testPassword, 503, "요청 ID")
		}
	}
	e.users.Stop()
	for _, path := range []string{"/signup", "/login"} {
		r := e.post(path, credentials(testEmail, testPassword))
		wantStatus(t, r, 503)
		id := r.header.Get("X-Request-ID")
		wantBody(t, r, id, `value="`+testEmail+`"`)
		wantNoBody(t, r, testPassword, "127.0.0.1", "rpc error")
		if strings.Count(e.logs.String(), id) < 2 {
			t.Error("원인 로그에 요청 ID가 없다")
		}
	}
}

func TestNextStaysOnSite(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	cookie := e.signUp()
	for next, want := range map[string]string{
		"/products/mug-white":           "/products/mug-white",
		"/products?q=%EC%BB%B5&page=2":  "/products?q=%EC%BB%B5&page=2",
		"":                              "/products",
		"products":                      "/products",
		"https://evil.example":          "/products",
		"https:evil.example":            "/products",
		"javascript:alert(1)":           "/products",
		"//evil.example":                "/products",
		"///evil.example":               "/products",
		`/\evil.example`:                "/products",
		`/./\evil.example`:              "/products", // 경로를 정리하면 /\evil.example이 된다.
		`/x/../\evil.example`:           "/products",
		"/\t/evil.example":              "/products",
		"/\r\nX:1":                      "/products",
		"/%0d%0aX:1":                    "/products",
		" //evil.example":               "/products",
		"/%zz":                          "/products",
		"/login":                        "/products",
		"/login?next=/x":                "/products",
		"/signup":                       "/products",
		"/signup#x":                     "/products",
		"/x/../login":                   "/products",
		"/./login":                      "/products",
		"/%6cogin":                      "/products",
		"/login/":                       "/products",
		"/" + strings.Repeat("a", 5000): "/products",
	} {
		form := credentials(testEmail, testPassword)
		form.Set("next", next)
		for how, r := range map[string]response{
			"POST": e.post("/login", form),
			"GET":  e.do("GET", "/login?next="+url.QueryEscape(next), "Cookie", cookie),
		} {
			if r.status != 303 || r.header.Get("Location") != want {
				t.Errorf("%s next=%.40q: %d %q, want %q", how, next, r.status, r.header.Get("Location"), want)
			}
			if r.header.Get("X") != "" {
				t.Error("응답 헤더가 끼어들었다")
			}
		}
	}
	// 경로를 정리한 뒤에도 외부 주소가 되지 않아야 한다.
	form := credentials(testEmail, testPassword)
	form.Set("next", "/.//evil.example")
	if to := e.post("/login", form).header.Get("Location"); strings.HasPrefix(to, "//") {
		t.Errorf("Location = %q", to)
	}
	// 입력 화면도 바꾼 값만 담는다.
	wantNoBody(t, e.get("/login?next=//evil.example"), "evil")
}

func TestCrossOriginPostIsRefused(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	cookie := e.signUp()
	before := e.user.Calls()
	for _, path := range []string{"/signup", "/login", "/logout"} {
		for _, h := range [][]string{
			{"Sec-Fetch-Site", "cross-site"},
			{"Sec-Fetch-Site", "same-site"},
			{"Origin", "https://evil.example"},
			{"Origin", "null"},
		} {
			r := e.post(path, credentials(testEmail, testPassword), append(h, "Cookie", cookie)...)
			wantStatus(t, r, 403)
			wantBody(t, r, "요청을 처리하지 않았습니다")
			if r.header.Get("Set-Cookie") != "" {
				t.Errorf("%s %v: 쿠키를 바꿨다", path, h)
			}
		}
	}
	if e.user.Calls() != before {
		t.Error("거부한 요청으로 user를 불렀다")
	}
	// 같은 출처의 요청은 통과한다. Caddy는 Host를 그대로 넘긴다.
	for _, h := range [][]string{{"Sec-Fetch-Site", "same-origin"}, {"Host", "shop.test.invalid", "Origin", "https://shop.test.invalid"}} {
		wantRedirect(t, e.post("/login", credentials(testEmail, testPassword), h...), "/products")
	}
}

func TestPagesWorkWithoutUser(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"stopped", "slow", "error"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			e := start(t, false, fakecatalog.Products())
			cookie := e.signUp()
			switch how {
			case "stopped":
				e.users.Stop()
			case "slow":
				e.user.SetDelay(10 * time.Second)
			case "error":
				e.user.SetError(status.Error(codes.Internal, "secret detail"))
			}
			for _, path := range []string{"/products", "/products/mug-white"} {
				began := time.Now()
				r := e.do("GET", path, "Cookie", cookie)
				if d := time.Since(began); d > time.Second {
					t.Errorf("%s: 응답까지 %s", path, d)
				}
				wantStatus(t, r, 200)
				wantBody(t, r, "화이트 머그컵")
				wantNoBody(t, r, "로그인", "로그아웃", "회원가입")
				if r.header.Get("Set-Cookie") != "" {
					t.Error("쿠키를 바꿨다")
				}
			}
		})
	}
}

// 상단용 조회가 상품 조회 시간에 더해지지 않아야 한다.
func TestSessionLookupRunsAlongsideCatalog(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	cookie := e.signUp()
	e.user.SetDelay(10 * time.Second)
	e.catalog.SetDelay(450 * time.Millisecond)
	began := time.Now()
	wantStatus(t, e.do("GET", "/products", "Cookie", cookie), 200)
	if d := time.Since(began); d > 850*time.Millisecond {
		t.Errorf("응답까지 %s", d)
	}
}

func TestLogOutWithoutUser(t *testing.T) {
	t.Parallel()
	for _, how := range []string{"stopped", "slow"} {
		t.Run(how, func(t *testing.T) {
			t.Parallel()
			e := start(t, false, nil)
			cookie := e.signUp()
			if how == "stopped" {
				e.users.Stop()
			} else {
				e.user.SetDelay(10 * time.Second)
			}
			began := time.Now()
			r := e.do("POST", "/logout", "Cookie", cookie)
			d := time.Since(began)
			wantStatus(t, r, 503)
			wantBody(t, r, "로그아웃하지 못했습니다", r.header.Get("X-Request-ID"), `method="post" action="/logout"`)
			if r.header.Get("Set-Cookie") != "" {
				t.Error("세션이 살아 있는데 쿠키를 바꿨다")
			}
			if d > 2400*time.Millisecond || (how == "slow" && d < 1900*time.Millisecond) {
				t.Errorf("응답까지 %s", d)
			}
		})
	}
}

func TestLoginTimeoutWithoutRetry(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	e.user.SetDelay(20 * time.Second)
	t.Run("slow", func(t *testing.T) {
		for _, path := range []string{"/signup", "/login"} {
			t.Run(path, func(t *testing.T) {
				t.Parallel()
				e := *e
				e.t = t
				began := time.Now()
				wantStatus(t, e.post(path, credentials(testEmail, testPassword)), 503)
				if d := time.Since(began); d < 4900*time.Millisecond || d > 6*time.Second {
					t.Errorf("응답까지 %s", d)
				}
			})
		}
	})
	if n := e.user.Calls(); n != 2 {
		t.Errorf("user 호출 = %d, 다시 시도하면 안 된다", n)
	}
}

func TestClientIP(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	e.signUp()
	for _, c := range [][2]string{
		{"203.0.113.7", "203.0.113.7"},
		{"198.51.100.1, 203.0.113.8", "203.0.113.8"},
		{"2001:DB8::1", "2001:db8::1"},
		{"::ffff:203.0.113.9", "203.0.113.9"},
		{"203.0.113.7, evil", "127.0.0.1"},
		{"", "127.0.0.1"},
	} {
		wantRedirect(t, e.post("/login", credentials(testEmail, testPassword), "X-Forwarded-For", c[0]), "/products")
		if got := e.user.ClientIP(); got != c[1] {
			t.Errorf("X-Forwarded-For %q: client_ip = %q, want %q", c[0], got, c[1])
		}
	}
}

func TestBodyLimit(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	cookie := e.signUp()
	before := e.user.Calls()
	for _, path := range []string{"/signup", "/login", "/logout"} {
		r := e.post(path, credentials(testEmail, strings.Repeat("a", 16<<10)), "Cookie", cookie)
		wantStatus(t, r, 413)
		wantBody(t, r, "입력한 내용이 너무 깁니다")
		if r.header.Get("Set-Cookie") != "" {
			t.Errorf("%s: 쿠키를 바꿨다", path)
		}
	}
	if n := e.user.Calls() - before; n > 3 { // 상단용 조회만
		t.Errorf("user 호출 = %d", n)
	}
}

func TestCacheControl(t *testing.T) {
	t.Parallel()
	e := start(t, false, fakecatalog.Products())
	cookie := e.signUp()
	for path, want := range map[string]string{
		"/products": "no-store", "/products/mug-white": "no-store", "/products/none": "no-store",
		"/nope": "no-store", "/": "no-store", "/login": "no-store", "/static/style.css": "no-cache",
	} {
		if got := e.do("GET", path, "Cookie", cookie).header.Get("Cache-Control"); got != want {
			t.Errorf("%s: Cache-Control = %q, want %q", path, got, want)
		}
	}
	if got := e.get("/products").header.Get("Cache-Control"); got != "no-cache" {
		t.Errorf("쿠키가 없을 때 Cache-Control = %q", got)
	}
	if got := e.post("/login", credentials(testEmail, "wrong-9271")).header.Get("Cache-Control"); got != "no-store" {
		t.Errorf("이메일이 있는 화면의 Cache-Control = %q", got)
	}
	before := e.user.Calls()
	e.do("GET", "/static/style.css", "Cookie", cookie)
	e.do("GET", "/healthz", "Cookie", cookie)
	if e.user.Calls() != before {
		t.Error("정적 파일이나 헬스체크로 user를 불렀다")
	}
}

func TestEscapesEmail(t *testing.T) {
	t.Parallel()
	e := start(t, false, nil)
	const evil = `"><script>alert(1)</script>@test.invalid`
	r := e.post("/login", credentials(evil, testPassword))
	wantStatus(t, r, 401)
	wantNoBody(t, r, "<script")
	wantBody(t, r, "&lt;script&gt;")
	in := e.post("/signup", credentials(evil, testPassword))
	wantRedirect(t, in, "/products")
	r = e.do("GET", "/products", "Cookie", "session="+sessionCookie(in).Value)
	wantBody(t, r, "&lt;script&gt;")
	wantNoBody(t, r, "<script")
}

func TestNoPersonalDataInTelemetry(t *testing.T) {
	t.Parallel()
	e := start(t, true, fakecatalog.Products())
	const ip = "203.0.113.77"
	from := []string{"X-Forwarded-For", ip}
	in := e.post("/signup", credentials(testEmail, testPassword), from...)
	wantRedirect(t, in, "/products")
	token := sessionCookie(in).Value
	from = append(from, "Cookie", "session="+token)
	e.post("/login", credentials(testEmail, "wrong-9271"), from...)
	e.do("GET", "/login?email="+url.QueryEscape(testEmail), from...)
	e.do("GET", "/products", from...)
	e.user.SetError(status.Error(codes.Internal, "down"))
	e.do("GET", "/products", from...)
	e.post("/login", credentials(testEmail, testPassword), from...)
	e.do("POST", "/logout", from...)
	e.waitSpans(14)

	all := e.logs.String()
	for _, s := range e.spans.Ended() {
		all += fmt.Sprintln(s.Name(), s.Attributes(), s.Events(), s.Status())
		for _, a := range s.Attributes() {
			if strings.HasPrefix(string(a.Key), "client.") {
				t.Errorf("추적에 접속 주소가 있다: %s", a.Key)
			}
		}
	}
	all += e.metricDump()
	for _, secret := range []string{testEmail, url.QueryEscape(testEmail), testPassword, "pass-9271", "wrong-9271", token, ip} {
		if strings.Contains(all, secret) {
			t.Errorf("로그, 추적, 지표에 %q가 남았다", secret)
		}
	}
	if !strings.Contains(all, "POST /login") {
		t.Error("로그인 요청이 기록되지 않았다")
	}
}
