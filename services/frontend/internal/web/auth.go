package web

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	userv1 "polyglot-shop/frontend/internal/genproto/userv1"
)

const (
	authTimeout      = 5 * time.Second
	logOutTimeout    = 2 * time.Second
	maxFormBytes     = 16 << 10
	maxEmailRunes    = 254
	minPasswordRunes = 8
)

type formData struct {
	Action, Next  string
	Email         string
	SignUp        bool
	Error         string // 화면 위쪽에 보여주는 오류
	Invalid       bool   // Error가 두 입력 칸의 값 때문이다.
	EmailError    string
	PasswordError string
	RequestID     string
}

func (s *server) form(w http.ResponseWriter, r *http.Request, code int, d formData) {
	title := "로그인"
	d.Action, d.SignUp = r.URL.Path, r.URL.Path == "/signup"
	if d.SignUp {
		title = "회원가입"
	}
	s.render(w, r, code, "auth", page{Title: title, Next: d.Next, Data: d})
}

func (s *server) authForm(w http.ResponseWriter, r *http.Request) {
	next := safeNext(r.URL.Query().Get("next"))
	if stateOf(r.Context()).account().Email != "" {
		http.Redirect(w, r, next, http.StatusSeeOther)
		return
	}
	s.form(w, r, http.StatusOK, formData{Next: next})
}

func (s *server) signUp(w http.ResponseWriter, r *http.Request) {
	s.authenticate(w, r, func(ctx context.Context, email, password, ip string) (*userv1.SessionResponse, error) {
		return s.user.SignUp(ctx, &userv1.SignUpRequest{Email: email, Password: password, ClientIp: ip})
	})
}

func (s *server) logIn(w http.ResponseWriter, r *http.Request) {
	s.authenticate(w, r, func(ctx context.Context, email, password, ip string) (*userv1.SessionResponse, error) {
		return s.user.LogIn(ctx, &userv1.LogInRequest{Email: email, Password: password, ClientIp: ip})
	})
}

type authCall func(ctx context.Context, email, password, ip string) (*userv1.SessionResponse, error)

// authenticate는 가입과 로그인의 공통 흐름이다. 비밀번호는 다시 보여주는 화면에 넣지 않는다.
func (s *server) authenticate(w http.ResponseWriter, r *http.Request, call authCall) {
	values, ok := s.readForm(w, r)
	if !ok {
		return
	}
	password := values.Get("password")
	d := formData{Next: safeNext(values.Get("next")), Email: strings.TrimSpace(values.Get("email"))}
	d.EmailError = checkEmail(d.Email)
	d.PasswordError = checkPassword(password, r.URL.Path == "/signup")
	if d.EmailError != "" || d.PasswordError != "" {
		s.form(w, r, http.StatusBadRequest, d)
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), authTimeout)
	defer cancel()
	res, err := call(ctx, d.Email, password, stateOf(r.Context()).clientIP)
	if err == nil {
		setSession(w, r, res.GetSessionToken(), time.Unix(res.GetExpiresAtUnix(), 0))
		http.Redirect(w, r, d.Next, http.StatusSeeOther)
		return
	}
	if errors.Is(r.Context().Err(), context.Canceled) {
		w.WriteHeader(statusClientClosed)
		return
	}
	code := http.StatusServiceUnavailable
	switch status.Code(err) {
	case codes.InvalidArgument:
		code, d.Invalid = http.StatusBadRequest, true
		d.Error = "이메일 주소와 비밀번호를 다시 확인해 주세요. 비밀번호는 8~128자입니다."
	case codes.Unauthenticated:
		code, d.Invalid = http.StatusUnauthorized, true
		d.Error = "이메일 또는 비밀번호가 올바르지 않습니다."
	case codes.AlreadyExists:
		code = http.StatusConflict
		d.EmailError = "이미 가입한 이메일입니다. 로그인하거나 다른 이메일을 입력해 주세요."
	case codes.ResourceExhausted:
		code = http.StatusTooManyRequests
		d.Error = "시도가 너무 많습니다. 잠시 후 다시 시도해 주세요."
	default:
		s.logUserError(r.Context(), "authentication request failed", err)
		d.Error = "지금은 처리할 수 없습니다. 잠시 후 다시 시도해 주세요."
		d.RequestID = requestID(r.Context())
	}
	s.form(w, r, code, d)
}

func (s *server) logOut(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.readForm(w, r); !ok {
		return
	}
	if token := sessionToken(r); token != "" {
		ctx, cancel := context.WithTimeout(r.Context(), logOutTimeout)
		defer cancel()
		if _, err := s.user.LogOut(ctx, &userv1.LogOutRequest{SessionToken: token}); err != nil {
			if errors.Is(r.Context().Err(), context.Canceled) {
				w.WriteHeader(statusClientClosed)
				return
			}
			s.logUserError(r.Context(), "logout failed", err)
			// 세션이 아직 살아 있을 수 있으므로 쿠키를 그대로 두고, 상단용 조회로 더 기다리게 하지 않는다.
			stateOf(r.Context()).account = nil
			s.message(w, r, http.StatusServiceUnavailable, messageData{
				Heading:   "로그아웃하지 못했습니다",
				Text:      "아직 로그인되어 있을 수 있습니다. 잠시 후 다시 시도해 주세요. 계속 같은 화면이 나오면 아래 요청 ID를 알려 주세요.",
				RequestID: requestID(r.Context()), RetryPost: "/logout"})
			return
		}
		clearSession(w, r)
	}
	http.Redirect(w, r, defaultNext, http.StatusSeeOther)
}

// readForm은 본문을 읽는다. 읽지 못하면 안내 화면을 보내고 false를 돌려준다.
func (s *server) readForm(w http.ResponseWriter, r *http.Request) (url.Values, bool) {
	r.Body = http.MaxBytesReader(w, r.Body, maxFormBytes)
	err := r.ParseForm()
	if err == nil {
		return r.PostForm, true
	}
	if tooLarge := (*http.MaxBytesError)(nil); errors.As(err, &tooLarge) {
		s.message(w, r, http.StatusRequestEntityTooLarge, messageData{
			Heading: "입력한 내용이 너무 깁니다", Text: "내용을 줄여서 다시 시도해 주세요."})
	} else {
		s.message(w, r, http.StatusBadRequest, messageData{
			Heading: "요청을 읽지 못했습니다", Text: "이전 화면에서 다시 시도해 주세요."})
	}
	return nil, false
}

func (s *server) crossOrigin(w http.ResponseWriter, r *http.Request) {
	s.message(w, r, http.StatusForbidden, messageData{
		Heading: "요청을 처리하지 않았습니다", Text: "다른 사이트에서 보낸 요청으로 보입니다. 이 사이트의 화면에서 다시 시도해 주세요."})
}

// checkEmail은 user와 같은 기준으로 형식을 확인하고, 틀리면 안내 문구를 돌려준다.
func checkEmail(email string) string {
	local, domain, _ := strings.Cut(email, "@")
	switch {
	case email == "":
		return "이메일을 입력해 주세요."
	case utf8.RuneCountInString(email) > maxEmailRunes:
		return "이메일은 254자 이내로 입력해 주세요."
	case local == "" || !strings.Contains(domain, ".") || !utf8.ValidString(email) ||
		strings.ContainsFunc(email, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }):
		return "이메일 주소를 name@example.com 형식으로 입력해 주세요."
	}
	return ""
}

// checkPassword는 분명히 틀린 값만 거른다. 최대 길이는 글자를 NFC로 바꿔 세는 user가 판단한다.
func checkPassword(password string, signUp bool) string {
	switch {
	case password == "":
		return "비밀번호를 입력해 주세요."
	case !utf8.ValidString(password):
		return "비밀번호에 쓸 수 없는 글자가 있습니다."
	case signUp && utf8.RuneCountInString(password) < minPasswordRunes:
		return "비밀번호를 8자 이상 입력해 주세요."
	}
	return ""
}
