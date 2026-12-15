#!/usr/bin/env bash
# 把 app/ 下的前端页面复制进 web/（go:embed），交叉编译出 Graviton（linux/arm64）静态二进制
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p web
cp ../app/shell.html ../app/agent.html ../app/index.html web/
export GOTOOLCHAIN=auto CGO_ENABLED=0 GOOS=${GOOS:-linux} GOARCH=${GOARCH:-arm64}
go vet ./...
go build -trimpath -ldflags "-s -w" -o "bin/demoapp-$GOOS-$GOARCH" .
ls -la "bin/demoapp-$GOOS-$GOARCH"
