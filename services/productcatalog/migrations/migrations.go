// Package migrations는 실행 파일에 포함되는 DB 마이그레이션이다.
//
// 자동 복구는 DB를 되돌리지 않으므로, 모든 변경은 직전 버전 코드에서도 동작해야 한다.
// 이미 배포한 파일은 고치지 않고 다음 번호의 파일을 추가한다.
package migrations

import "embed"

//go:embed *.sql
var FS embed.FS
