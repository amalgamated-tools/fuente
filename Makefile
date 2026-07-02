BACKEND_DIR := backend

.PHONY: dev run build test tidy protos lint hardfmt fmt update-backend-deps modernize testsum

GOLANGCI_LINT_CMD = go run github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.11.3

## dev: start the Go server with live reload via air (pinned as a go tool)
dev:
	cd $(BACKEND_DIR) && go tool air -c .air.toml

## run: start the Go server once (no reload)
run:
	cd $(BACKEND_DIR) && go run ./cmd/server

## build: compile the server binary
build:
	cd $(BACKEND_DIR) && go build ./cmd/server

lint:
	cd $(BACKEND_DIR) && $(GOLANGCI_LINT_CMD) run ./... --max-issues-per-linter 0 --max-same-issues 0

fmt:
	cd $(BACKEND_DIR) && go fmt ./...

hardfmt:
	cd $(BACKEND_DIR) && go run mvdan.cc/gofumpt@v0.9.2 -w -l .

## test: run the backend test suite
test:
	cd $(BACKEND_DIR) && go test -race ./...

## testsum: run the backend test suite with gotestsum for richer output
testsum:
	cd $(BACKEND_DIR) && go run gotest.tools/gotestsum@v1.13.0 -- -race -v ./...

modernize:
	cd $(BACKEND_DIR) && go run golang.org/x/tools/go/analysis/passes/modernize/cmd/modernize@v0.36.0 -fix ./...

# Update Go dependencies (if needed)
update-backend-deps:
	cd $(BACKEND_DIR) && go get -t -u ./... && go mod tidy

## tidy: sync go.mod/go.sum
tidy:
	cd $(BACKEND_DIR) && go mod tidy

## protos: regenerate Go + Swift models from proto/health.proto
protos:
	./compile_protos.sh
