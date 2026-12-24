// Package frontend는 화면 파일을 실행 파일에 포함한다.
package frontend

import "embed"

//go:embed templates static
var Assets embed.FS
