# syntax=docker/dockerfile:1
FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/signald .

FROM alpine:3.20
RUN adduser -D -H -u 10001 signald
COPY --from=build /out/signald /usr/local/bin/signald
USER signald
EXPOSE 50011/tcp 50012/udp
HEALTHCHECK --interval=30s --timeout=3s CMD wget -q -O /dev/null http://127.0.0.1:50011/healthz || exit 1
ENTRYPOINT ["signald"]
