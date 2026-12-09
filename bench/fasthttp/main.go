package main

import (
	"os"
	"strconv"

	"github.com/valyala/fasthttp"
)

func main() {
	addr := "127.0.0.1:18087"
	for i := 1; i < len(os.Args); i++ {
		if os.Args[i] == "--port" && i+1 < len(os.Args) {
			i++
			port, err := strconv.Atoi(os.Args[i])
			if err != nil {
				os.Exit(2)
			}
			addr = "127.0.0.1:" + strconv.Itoa(port)
		}
	}
	if err := fasthttp.ListenAndServe(addr, func(ctx *fasthttp.RequestCtx) {
		switch string(ctx.Path()) {
		case "/plaintext":
			ctx.SetContentType("text/plain; charset=utf-8")
			ctx.SetBodyString("Hello, World!")
		case "/document":
			ctx.SetContentType("application/json")
			ctx.SetBodyString(`{"message":"Hello, World!"}`)
		default:
			ctx.SetStatusCode(fasthttp.StatusNotFound)
		}
	}); err != nil {
		os.Exit(1)
	}
}
