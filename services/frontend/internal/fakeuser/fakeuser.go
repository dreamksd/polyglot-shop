// Package fakeuser는 테스트와 화면 확인에 쓰는 가짜 회원 서비스다. 운영 이미지에는 넣지 않는다.
package fakeuser

import (
	"context"
	"crypto/rand"
	"fmt"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"

	userv1 "polyglot-shop/frontend/internal/genproto/userv1"
)

type account struct {
	user     *userv1.User
	password string
}

type Server struct {
	userv1.UnimplementedUserServiceServer

	mu       sync.Mutex
	accounts map[string]account
	sessions map[string]*userv1.User
	delay    time.Duration
	err      error
	calls    int
	clientIP string
}

func New() *Server {
	return &Server{accounts: map[string]account{}, sessions: map[string]*userv1.User{}}
}

// SetDelay는 이후 모든 응답을 d만큼 늦춘다.
func (s *Server) SetDelay(d time.Duration) { s.mu.Lock(); s.delay = d; s.mu.Unlock() }

// SetError는 이후 모든 요청을 err로 실패시킨다.
func (s *Server) SetError(err error) { s.mu.Lock(); s.err = err; s.mu.Unlock() }

// Calls는 지금까지 받은 요청 수다.
func (s *Server) Calls() int { s.mu.Lock(); defer s.mu.Unlock(); return s.calls }

// ClientIP는 마지막 가입·로그인 요청에 실려 온 접속 주소다.
func (s *Server) ClientIP() string { s.mu.Lock(); defer s.mu.Unlock(); return s.clientIP }

// newID는 실제 서비스와 같은 UUID 모양의 값이다.
func newID() string {
	b := make([]byte, 16)
	rand.Read(b)
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}

func (s *Server) enter(ctx context.Context) error {
	s.mu.Lock()
	s.calls++
	delay, err := s.delay, s.err
	s.mu.Unlock()
	select {
	case <-time.After(delay):
		return err
	case <-ctx.Done():
		return status.FromContextError(ctx.Err()).Err()
	}
}

// issue는 mu를 잡은 상태에서 부른다.
func (s *Server) issue(u *userv1.User) *userv1.SessionResponse {
	token := rand.Text()
	s.sessions[token] = u
	return &userv1.SessionResponse{User: u, SessionToken: token, ExpiresAtUnix: time.Now().Add(7 * 24 * time.Hour).Unix()}
}

func (s *Server) SignUp(ctx context.Context, r *userv1.SignUpRequest) (*userv1.SessionResponse, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.clientIP = r.ClientIp
	email := strings.ToLower(strings.TrimSpace(r.Email))
	if n := utf8.RuneCountInString(r.Password); n < 8 || n > 128 || !strings.Contains(email, "@") {
		return nil, status.Error(codes.InvalidArgument, "invalid argument")
	}
	if _, ok := s.accounts[email]; ok {
		return nil, status.Error(codes.AlreadyExists, "already exists")
	}
	u := &userv1.User{Id: newID(), Email: email}
	s.accounts[email] = account{u, r.Password}
	return s.issue(u), nil
}

func (s *Server) LogIn(ctx context.Context, r *userv1.LogInRequest) (*userv1.SessionResponse, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.clientIP = r.ClientIp
	a, ok := s.accounts[strings.ToLower(strings.TrimSpace(r.Email))]
	if !ok || a.password != r.Password {
		return nil, status.Error(codes.Unauthenticated, "unauthenticated")
	}
	return s.issue(a.user), nil
}

func (s *Server) GetSession(ctx context.Context, r *userv1.GetSessionRequest) (*userv1.User, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if u, ok := s.sessions[r.SessionToken]; ok {
		return u, nil
	}
	return nil, status.Error(codes.Unauthenticated, "unauthenticated")
}

func (s *Server) LogOut(ctx context.Context, r *userv1.LogOutRequest) (*userv1.LogOutResponse, error) {
	if err := s.enter(ctx); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.sessions, r.SessionToken)
	return &userv1.LogOutResponse{}, nil
}
