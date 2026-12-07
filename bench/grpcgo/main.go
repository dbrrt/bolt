package main

import (
	"io"
	"net"
	"net/http"
	"os"
	"strconv"

	"golang.org/x/net/http2"
)

func main() {
	addr := "127.0.0.1:18094"
	for i := 1; i < len(os.Args); i++ {
		if os.Args[i] == "--addr" && i+1 < len(os.Args) {
			i++
			addr = os.Args[i]
		} else if os.Args[i] == "--port" && i+1 < len(os.Args) {
			i++
			port, err := strconv.Atoi(os.Args[i])
			if err != nil {
				os.Exit(2)
			}
			addr = "127.0.0.1:" + strconv.Itoa(port)
		}
	}
	payload := append([]byte{0, 0, 0, 0, 13}, []byte("Hello, World!")...)
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/Greeter/SayHello" {
			http.NotFound(w, r)
			return
		}
		_, _ = io.Copy(io.Discard, r.Body)
		w.Header().Set("Trailer", "Grpc-Status")
		w.Header().Set("Content-Type", "application/grpc")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(payload)
		w.Header().Set("Grpc-Status", "0")
	})
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		os.Exit(1)
	}
	h2 := &http2.Server{}
	for {
		c, err := ln.Accept()
		if err != nil {
			os.Exit(1)
		}
		go h2.ServeConn(c, &http2.ServeConnOpts{Handler: handler})
	}
}
