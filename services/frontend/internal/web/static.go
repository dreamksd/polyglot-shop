package web

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"io/fs"
	"net/http"
	"strings"
	"time"
)

// static은 실행 파일에 든 정적 파일을 내보낸다. 폴더 목록은 보여주지 않는다.
func (s *server) static(files fs.FS) (http.Handler, error) {
	type file struct {
		body []byte
		etag string
	}
	all := map[string]file{}
	err := fs.WalkDir(files, ".", func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		b, err := fs.ReadFile(files, path)
		if err != nil {
			return err
		}
		sum := sha256.Sum256(b)
		all[path] = file{b, `"` + hex.EncodeToString(sum[:8]) + `"`}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		name := strings.TrimPrefix(r.URL.Path, "/static/")
		f, ok := all[name]
		if !ok {
			s.pageNotFound(w, r)
			return
		}
		if strings.HasSuffix(name, ".svg") { // 운영 이미지에는 시스템 MIME 목록이 없다.
			w.Header().Set("Content-Type", "image/svg+xml")
		}
		// 배포 직후 새 화면이 이전 CSS와 섞이지 않도록 매번 ETag로 확인하게 한다.
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("ETag", f.etag)
		http.ServeContent(w, r, name, time.Time{}, bytes.NewReader(f.body))
	}), nil
}
