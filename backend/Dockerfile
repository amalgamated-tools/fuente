FROM golang:1.26-alpine AS backend
ARG VERSION=dev
WORKDIR /app
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN go build -ldflags "-X github.com/amalgamated-tools/fuente/cmd/server.version=${VERSION}" -o fuente ./cmd/server

# Final image
FROM alpine:3.21
RUN apk add --no-cache ca-certificates tzdata
WORKDIR /app

COPY --from=backend /app/fuente .

RUN mkdir -p /data

EXPOSE 8080

CMD ["./fuente"]
