FROM golang:1.23-alpine AS build

WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY *.go ./
RUN CGO_ENABLED=0 go build -o /out/bridge .

FROM gcr.io/distroless/static-debian12

COPY --from=build /out/bridge /bridge

EXPOSE 5000

ENTRYPOINT ["/bridge"]
