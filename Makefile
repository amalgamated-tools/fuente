BACKEND_DIR := backend

.PHONY: dev run build test tidy protos

## dev: start the Go server with live reload via air (pinned as a go tool)
dev:
	cd $(BACKEND_DIR) && go tool air -c .air.toml

## run: start the Go server once (no reload)
run:
	cd $(BACKEND_DIR) && go run ./cmd/server

## build: compile the server binary
build:
	cd $(BACKEND_DIR) && go build ./cmd/server

## test: run the backend test suite
test:
	cd $(BACKEND_DIR) && go test ./...

## tidy: sync go.mod/go.sum
tidy:
	cd $(BACKEND_DIR) && go mod tidy

## protos: regenerate Go + Swift models from proto/health.proto
protos:
	./compile_protos.sh
