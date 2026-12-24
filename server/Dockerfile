# syntax=docker/dockerfile:1
FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/ledgerd .

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata wget su-exec \
    && adduser -D -H -u 10001 ledger
WORKDIR /app
COPY --from=build /out/ledgerd /usr/local/bin/ledgerd
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod 755 /usr/local/bin/docker-entrypoint.sh \
    && mkdir -p /data && chown ledger:ledger /data
VOLUME ["/data"]
EXPOSE 50009
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["serve", "--data", "/data", "--addr", "0.0.0.0:50009"]
