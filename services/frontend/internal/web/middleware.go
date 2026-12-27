package web

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"net/http"
	"runtime/debug"
	"time"

	"go.opentelemetry.io/contrib/instrumentation/net/http/otelhttp"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/trace"

	"polyglot-shop/frontend/internal/telemetry"
)

const healthPath = "/healthz"

type statusWriter struct {
	http.ResponseWriter
	status int
}

func (w *statusWriter) WriteHeader(code int) {
	if w.status == 0 {
		w.status = code
	}
	w.ResponseWriter.WriteHeader(code)
}

func (w *statusWriter) Write(b []byte) (int, error) {
	if w.status == 0 {
		w.status = http.StatusOK
	}
	return w.ResponseWriter.Write(b)
}

func (w *statusWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

func (s *server) middleware(next http.Handler, p telemetry.Providers) http.Handler {
	return hideClientIP(otelhttp.NewHandler(s.common(next), "http",
		otelhttp.WithTracerProvider(p.Tracer),
		otelhttp.WithMeterProvider(p.Meter),
		otelhttp.WithPropagators(p.Propagator),
		// 인터넷에서 바로 들어오는 요청이므로 trace를 새로 시작한다. 받은 값은 연결 정보로만 남긴다.
		otelhttp.WithPublicEndpointFn(func(*http.Request) bool { return true }),
		otelhttp.WithFilter(func(r *http.Request) bool { return r.URL.Path != healthPath }),
	))
}

type clientIPKey struct{}

// hideClientIP는 접속 주소를 시도 횟수 제한에만 쓰도록 따로 두고, 계측 라이브러리가 추적에 남기지 못하게 요청에서 지운다.
func hideClientIP(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r2 := r.WithContext(context.WithValue(r.Context(), clientIPKey{}, clientIP(r)))
		r2.Header = r.Header.Clone()
		r2.Header.Del("X-Forwarded-For")
		r2.RemoteAddr = ""
		next.ServeHTTP(w, r2)
	})
}

// common은 공통 헤더, 요청 ID, 접속 로그, panic 처리를 맡는다.
func (s *server) common(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		began := time.Now()
		id := newRequestID(r.Context())
		h := w.Header()
		h.Set("X-Request-ID", id)
		h.Set("Content-Security-Policy", "default-src 'self'")
		h.Set("X-Content-Type-Options", "nosniff")
		// 이메일이 들어갈 수 있는 화면은 브라우저나 중간 서버에 남기지 않는다. 정적 파일은 따로 정한다.
		if _, err := r.Cookie(sessionCookie); err == nil || r.Method == http.MethodPost {
			h.Set("Cache-Control", "no-store")
		}

		// 검색어에 개인정보가 들어올 수 있으므로 계측 라이브러리가 남긴 값을 덮어쓴다.
		if r.URL.RawQuery != "" {
			trace.SpanFromContext(r.Context()).SetAttributes(attribute.String("url.query", "REDACTED"))
		}

		sw := &statusWriter{ResponseWriter: w}
		ip, _ := r.Context().Value(clientIPKey{}).(string)
		st := &state{requestID: id, clientIP: ip}
		inner := r.WithContext(context.WithValue(r.Context(), stateKey{}, st))
		defer func() {
			if v := recover(); v != nil {
				s.log.ErrorContext(inner.Context(), "panic", "request_id", id, "error", v, "stack", string(debug.Stack()))
				if sw.status == 0 {
					st.account = nil
					s.message(sw, inner, http.StatusInternalServerError, messageData{
						Heading: "화면을 보여주지 못했습니다", Text: "잠시 후 다시 시도해 주세요. 계속 같은 화면이 나오면 아래 요청 ID를 알려 주세요.",
						RequestID: id})
				}
			}
			// otelhttp가 지표와 span 이름에 경로 틀을 쓰도록 돌려준다.
			r.Pattern = inner.Pattern
			if r.URL.Path == healthPath {
				return
			}
			// 검색어와 실제 경로는 남기지 않는다.
			s.log.InfoContext(inner.Context(), "request", "request_id", id, "method", r.Method,
				"route", inner.Pattern, "status", sw.status, "duration_ms", time.Since(began).Milliseconds())
		}()
		next.ServeHTTP(sw, inner)
	})
}

// newRequestID는 추적 중이면 trace_id를, 아니면 같은 모양의 무작위 값을 쓴다.
func newRequestID(ctx context.Context) string {
	if sc := trace.SpanContextFromContext(ctx); sc.IsValid() {
		return sc.TraceID().String()
	}
	b := make([]byte, 16)
	rand.Read(b)
	return hex.EncodeToString(b)
}
