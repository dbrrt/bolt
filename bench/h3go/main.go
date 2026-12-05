// HTTP/3 comparison server and load client using quic-go.
// A sample is one new connection and one GET. This is not a ranking claim.
package main

import (
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"sort"
	"sync"
	"sync/atomic"
	"time"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/http3"
)

func main() {
	mode := flag.String("mode", "server", "server or load")
	addr := flag.String("addr", "127.0.0.1:18091", "listen address")
	url := flag.String("url", "https://127.0.0.1:18091/plaintext", "request URL")
	cert := flag.String("cert", "", "PEM certificate")
	key := flag.String("key", "", "PEM key")
	name := flag.String("name", "quic-go", "row name")
	connections := flag.Int("connections", 64, "parallel workers")
	warmup := flag.Int("warmup", 1, "warmup seconds")
	duration := flag.Int("duration", 3, "measured seconds")
	flag.Parse()

	if *mode == "server" {
		if err := serve(*addr, *cert, *key); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	if err := load(*name, *url, *connections, *warmup, *duration); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func serve(addr, certFile, keyFile string) error {
	packet, err := net.ListenPacket("udp4", addr)
	if err != nil {
		return err
	}
	tr := &quic.Transport{Conn: packet, ConnectionIDLength: 8}
	pair, err := tls.LoadX509KeyPair(certFile, keyFile)
	if err != nil {
		return err
	}
	tlsConf := http3.ConfigureTLSConfig(&tls.Config{
		Certificates: []tls.Certificate{pair},
		NextProtos:   []string{http3.NextProtoH3},
	})
	ln, err := tr.ListenEarly(tlsConf, &quic.Config{})
	if err != nil {
		return err
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/plaintext", func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "Hello, World!")
	})
	server := http3.Server{Handler: mux}
	return server.ServeListener(ln)
}

func load(name, rawURL string, connections, warmup, duration int) error {
	if connections < 1 {
		connections = 1
	}
	start := time.Now()
	warmUntil := start.Add(time.Duration(warmup) * time.Second)
	end := warmUntil.Add(time.Duration(duration) * time.Second)

	var requests atomic.Uint64
	var errors atomic.Uint64
	var mu sync.Mutex
	samples := make([]int64, 0, 65536)

	var wg sync.WaitGroup
	for i := 0; i < connections; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for time.Now().Before(end) {
				t0 := time.Now()
				err := oneGet(rawURL)
				t1 := time.Now()
				if err != nil {
					if !t1.Before(warmUntil) {
						errors.Add(1)
					}
					continue
				}
				if t1.Before(warmUntil) {
					continue
				}
				requests.Add(1)
				us := t1.Sub(t0).Microseconds()
				mu.Lock()
				samples = append(samples, us)
				mu.Unlock()
			}
		}()
	}
	wg.Wait()

	sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
	secs := float64(duration)
	if secs < 1 {
		secs = 1
	}
	rps := float64(requests.Load()) / secs
	fmt.Printf("%-16s %-24s %10.0f req/s   p50 %6.2f ms   p99 %6.2f ms   errors %d\n",
		name, "h3-plaintext-handshake", rps, pct(samples, 50), pct(samples, 99), errors.Load())
	return nil
}

func oneGet(rawURL string) error {
	tr := &http3.Transport{
		TLSClientConfig: &tls.Config{
			InsecureSkipVerify: true,
			NextProtos:         []string{http3.NextProtoH3},
		},
		QUICConfig: &quic.Config{},
	}
	defer tr.Close()
	req, err := http.NewRequest(http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	resp, err := tr.RoundTrip(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	if resp.StatusCode != 200 || string(body) != "Hello, World!" {
		return fmt.Errorf("status %d", resp.StatusCode)
	}
	return nil
}

func pct(samples []int64, p int) float64 {
	if len(samples) == 0 {
		return 0
	}
	idx := len(samples) * p / 100
	if idx >= len(samples) {
		idx = len(samples) - 1
	}
	return float64(samples[idx]) / 1000
}
