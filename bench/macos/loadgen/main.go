// Command loadgen is a closed-loop HTTP/1.1 load generator for the native macOS
// zhttpd vs nginx benchmark (bench/macos/run_macos.py). Go standard library only.
//
// Every connection sends one GET, reads the whole response (Content-Length) and
// sends the next one. A warm-up phase runs first on the same connections; only
// requests that complete inside the measurement window are counted. When the
// window opens, "measure-start" is written to stderr so the driver can start
// sampling server CPU and memory at the same moment. The result is one JSON
// object on stdout.
//
// Keep-alive off: one TCP connection per request ("Connection: close"); the
// latency includes connect(). The client closes with SO_LINGER 0 so loopback
// runs do not exhaust the macOS ephemeral port range with TIME_WAIT sockets.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	readBufferBytes   = 64 * 1024
	dialTimeout       = 5 * time.Second
	ioTimeout         = 30 * time.Second
	errorBackoff      = 10 * time.Millisecond
	nanosPerMilli     = 1e6
	statusOKMin       = 200
	statusOKMax       = 299
	measureStartToken = "measure-start"
)

var percentiles = []float64{50, 90, 95, 99, 99.9}

type worker struct {
	latencies []int64
	ok        int64
	bad       int64
	errs      int64
	bytes     int64
}

type result struct {
	Connections   int                `json:"connections"`
	KeepAlive     bool               `json:"keepalive"`
	Path          string             `json:"path"`
	DurationS     float64            `json:"duration_s"`
	WarmupS       float64            `json:"warmup_s"`
	Procs         int                `json:"gomaxprocs"`
	Requests      int64              `json:"requests"`
	Non2xx        int64              `json:"non_2xx"`
	Errors        int64              `json:"errors"`
	BodyBytes     int64              `json:"body_bytes"`
	RequestsPerS  float64            `json:"requests_per_s"`
	MiBPerS       float64            `json:"mib_per_s"`
	LatencyMs     map[string]float64 `json:"latency_ms"`
	LatencyMeanMs float64            `json:"latency_mean_ms"`
	LatencyMaxMs  float64            `json:"latency_max_ms"`
}

func readResponse(r *bufio.Reader) (status int, body int64, close bool, err error) {
	line, err := r.ReadString('\n')
	if err != nil {
		return 0, 0, false, err
	}
	parts := strings.SplitN(strings.TrimSpace(line), " ", 3)
	if len(parts) < 2 {
		return 0, 0, false, fmt.Errorf("bad status line %q", line)
	}
	if status, err = strconv.Atoi(parts[1]); err != nil {
		return 0, 0, false, err
	}
	length := int64(-1)
	for {
		h, err := r.ReadString('\n')
		if err != nil {
			return 0, 0, false, err
		}
		h = strings.TrimRight(h, "\r\n")
		if h == "" {
			break
		}
		k, v, ok := strings.Cut(h, ":")
		if !ok {
			continue
		}
		v = strings.TrimSpace(v)
		switch strings.ToLower(k) {
		case "content-length":
			if length, err = strconv.ParseInt(v, 10, 64); err != nil {
				return 0, 0, false, err
			}
		case "connection":
			close = strings.EqualFold(v, "close")
		case "transfer-encoding":
			return 0, 0, false, errors.New("chunked responses are not supported")
		}
	}
	if length < 0 {
		return 0, 0, false, errors.New("response without Content-Length")
	}
	n, err := io.CopyN(io.Discard, r, length)
	return status, n, close, err
}

func main() {
	addr := flag.String("addr", "127.0.0.1:48080", "server host:port")
	path := flag.String("path", "/", "request path")
	conns := flag.Int("c", 64, "concurrent connections")
	duration := flag.Duration("d", 10*time.Second, "measurement window")
	warmup := flag.Duration("warmup", 2*time.Second, "warm-up before the window")
	keepAlive := flag.Bool("keepalive", true, "reuse connections")
	procs := flag.Int("procs", runtime.GOMAXPROCS(0), "GOMAXPROCS for the generator")
	flag.Parse()
	runtime.GOMAXPROCS(*procs)

	req := fmt.Sprintf("GET %s HTTP/1.1\r\nHost: localhost\r\nUser-Agent: zhttpd-bench-loadgen\r\n", *path)
	if !*keepAlive {
		req += "Connection: close\r\n"
	}
	reqBytes := []byte(req + "\r\n")

	start := time.Now()
	windowStart := start.Add(*warmup)
	windowEnd := windowStart.Add(*duration)
	var recording atomic.Bool
	workers := make([]*worker, *conns)
	var wg sync.WaitGroup
	for i := range workers {
		w := &worker{}
		workers[i] = w
		wg.Add(1)
		go func() {
			defer wg.Done()
			var c net.Conn
			var r *bufio.Reader
			drop := func() {
				if c != nil {
					if tc, ok := c.(*net.TCPConn); ok {
						tc.SetLinger(0)
					}
					c.Close()
					c = nil
				}
			}
			defer drop()
			for {
				t0 := time.Now()
				if !t0.Before(windowEnd) {
					return
				}
				if c == nil {
					var err error
					if c, err = net.DialTimeout("tcp", *addr, dialTimeout); err != nil {
						if recording.Load() {
							w.errs++
						}
						c = nil
						time.Sleep(errorBackoff)
						continue
					}
					if r == nil {
						r = bufio.NewReaderSize(c, readBufferBytes)
					} else {
						r.Reset(c)
					}
				}
				c.SetDeadline(t0.Add(ioTimeout))
				_, err := c.Write(reqBytes)
				var status int
				var n int64
				var closing bool
				if err == nil {
					status, n, closing, err = readResponse(r)
				}
				t1 := time.Now()
				inWindow := !t0.Before(windowStart) && !t1.After(windowEnd)
				if err != nil {
					if inWindow {
						w.errs++
					}
					drop()
					continue
				}
				if inWindow {
					w.latencies = append(w.latencies, t1.Sub(t0).Nanoseconds())
					w.bytes += n
					if status >= statusOKMin && status <= statusOKMax {
						w.ok++
					} else {
						w.bad++
					}
				}
				if closing || !*keepAlive {
					drop()
				}
			}
		}()
	}
	time.Sleep(time.Until(windowStart))
	recording.Store(true)
	fmt.Fprintln(os.Stderr, measureStartToken)
	wg.Wait()

	var all []int64
	res := result{Connections: *conns, KeepAlive: *keepAlive, Path: *path, DurationS: duration.Seconds(),
		WarmupS: warmup.Seconds(), Procs: *procs, LatencyMs: map[string]float64{}}
	for _, w := range workers {
		all = append(all, w.latencies...)
		res.Requests += w.ok + w.bad
		res.Non2xx += w.bad
		res.Errors += w.errs
		res.BodyBytes += w.bytes
	}
	sort.Slice(all, func(i, j int) bool { return all[i] < all[j] })
	secs := duration.Seconds()
	res.RequestsPerS = float64(res.Requests-res.Non2xx) / secs
	res.MiBPerS = float64(res.BodyBytes) / secs / (1 << 20)
	if len(all) > 0 {
		var sum int64
		for _, v := range all {
			sum += v
		}
		res.LatencyMeanMs = float64(sum) / float64(len(all)) / nanosPerMilli
		res.LatencyMaxMs = float64(all[len(all)-1]) / nanosPerMilli
		for _, p := range percentiles {
			idx := int(p / 100 * float64(len(all)-1))
			res.LatencyMs["p"+strconv.FormatFloat(p, 'f', -1, 64)] = float64(all[idx]) / nanosPerMilli
		}
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", " ")
	if err := enc.Encode(res); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
