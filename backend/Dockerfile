FROM golang:1.25-alpine AS backend
ARG VERSION=dev
WORKDIR /app
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN go build -ldflags "-X main.version=${VERSION}" -o fuente ./cmd/server

# Stage 3: Final image
FROM alpine:3.21
RUN apk add --no-cache ca-certificates tzdata
WORKDIR /app

COPY --from=backend /app/fuente .
COPY --from=backend /app/db/migrations/ ./db/migrations/

RUN mkdir -p /data

EXPOSE 8080

CMD ["./fuente"]
