package web

import (
	"context"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"strings"
	"sync"
	"time"
	"unicode"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	userv1 "polyglot-shop/frontend/internal/genproto/userv1"
)

const (
	sessionCookie  = "session"
	sessionTimeout = 500 * time.Millisecond
	defaultNext    = "/products"
	maxNextBytes   = 2048
)

// account는 화면 상단의 계정 영역이다. 빈 값이면 영역을 숨긴다.
type account struct {
	Known   bool   // user가 답했거나 쿠키가 없어 로그인 여부를 안다.
	UserID  string // Known인데 비어 있으면 비회원이다.
	Email   string
	expired bool // 쿠키의 세션이 더 이상 유효하지 않다.
}

// state는 요청 하나를 처리하는 동안 함께 쓰는 값이다.
type state struct {
	requestID string
	clientIP  string
	// account는 user에 한 번만 묻는다. nil이면 묻지 않고 계정 영역을 숨긴다.
	account func() account
}

type stateKey struct{}

func stateOf(ctx context.Context) *state {
	if st, ok := ctx.Value(stateKey{}).(*state); ok {
		return st
	}
	return &state{}
}

func requestID(ctx context.Context) string { return stateOf(ctx).requestID }

// withAccount는 이후 화면에서 로그인 상태를 알 수 있게 한다. 실제 조회는 필요할 때 한다.
func (s *server) withAccount(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ctx, token := r.Context(), sessionToken(r)
		stateOf(ctx).account = sync.OnceValue(func() account { return s.lookUp(ctx, token) })
		next.ServeHTTP(w, r)
	})
}

// prefetch는 로그인 상태 조회를 먼저 시작해 상품 조회와 동시에 진행되게 한다.
func prefetch(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if sessionToken(r) != "" {
			go stateOf(r.Context()).account()
		}
		next(w, r)
	}
}

func (s *server) lookUp(ctx context.Context, token string) account {
	if token == "" {
		return account{Known: true}
	}
	call, cancel := context.WithTimeout(ctx, sessionTimeout)
	defer cancel()
	u, err := s.user.GetSession(call, &userv1.GetSessionRequest{SessionToken: token})
	switch status.Code(err) {
	case codes.OK:
		return account{Known: true, UserID: u.GetId(), Email: u.GetEmail()}
	case codes.Unauthenticated:
		return account{Known: true, expired: true}
	}
	if ctx.Err() == nil {
		s.logCallError(ctx, "session lookup failed", err)
	}
	return account{}
}

// logCallError는 코드만 남긴다. 오류 문구에 개인정보나 장바구니 토큰이 섞여 올 가능성을 없앤다.
func (s *server) logCallError(ctx context.Context, msg string, err error) {
	s.log.ErrorContext(ctx, msg, "request_id", requestID(ctx), "code", status.Code(err).String())
}

func sessionToken(r *http.Request) string {
	c, err := r.Cookie(sessionCookie)
	if err != nil {
		return ""
	}
	return c.Value
}

func setSession(w http.ResponseWriter, r *http.Request, token string, expires time.Time) {
	setCookie(w, r, sessionCookie, token, expires)
}

func clearSession(w http.ResponseWriter, r *http.Request) { clearCookie(w, r, sessionCookie) }

func setCookie(w http.ResponseWriter, r *http.Request, name, value string, expires time.Time) {
	c := newCookie(r, name)
	c.Value, c.Expires = value, expires
	http.SetCookie(w, c)
}

func clearCookie(w http.ResponseWriter, r *http.Request, name string) {
	c := newCookie(r, name)
	c.MaxAge = -1
	http.SetCookie(w, c)
}

func newCookie(r *http.Request, name string) *http.Cookie {
	return &http.Cookie{Name: name, Path: "/", HttpOnly: true, SameSite: http.SameSiteLaxMode,
		Secure: r.Header.Get("X-Forwarded-Proto") == "https"}
}

// clientIP는 Caddy가 덧붙인 마지막 주소다. 그 앞의 값은 요청자가 꾸밀 수 있다.
func clientIP(r *http.Request) string {
	forwarded := strings.Join(r.Header.Values("X-Forwarded-For"), ",")
	last := strings.TrimSpace(forwarded[strings.LastIndex(forwarded, ",")+1:])
	if ip, err := netip.ParseAddr(last); err == nil {
		return ip.Unmap().WithZone("").String()
	}
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	return host
}

// safeNext는 로그인 뒤 돌아갈 주소를 이 사이트 안으로 제한한다.
func safeNext(next string) string {
	u, err := url.Parse(next)
	if err != nil || len(next) > maxNextBytes || !strings.HasPrefix(next, "/") || strings.HasPrefix(next, "//") ||
		// 브라우저는 \를 /로 읽고, 이동 주소는 정리되므로 어느 위치에 있어도 받지 않는다.
		strings.Contains(next+u.Path, `\`) || strings.ContainsFunc(next+u.Path, unicode.IsControl) {
		return defaultNext
	}
	switch path.Clean(u.Path) {
	case "/login", "/signup", "/logout":
		return defaultNext
	}
	return next
}

// authURL은 끝난 뒤 next로 돌아오는 로그인·가입 화면 주소다.
func authURL(path, next string) string {
	if next == defaultNext {
		return path
	}
	return path + "?" + url.Values{"next": {next}}.Encode()
}
