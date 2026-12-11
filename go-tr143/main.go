// TR-143 HTTP download/upload endpoint.
//
// GET  /downloads/stream    in-RAM incompressible object (default 2 GiB, sendfile)
// GET  /downloads/<file>    static file from -dir, sendfile, Content-Length
// GET  /downloads/<size>.bin a file of that size (e.g. 2500MB.bin, 1GB.bin) cut from the in-RAM object,
//
//	for CPEs that want a file name in the URL; a real file of that name in -dir wins
//
// GET  /downloads/<N>s.bin   timed: streams for N seconds (1-60, e.g. 12s.bin) or -timed-max bytes, whichever comes
//
//	first, then closes the connection. No Content-Length, so the close is the end of file.
//
// GET  /downloads/<N>s-<bytes>.bin the same with its own byte limit (e.g. 12s-3300000000.bin), up to -max-file
//
// PUT  /uploads/<name>      drain the body, then 200 OK
// POST /uploads/<name>      same as PUT
//
// HTTP/1.1 only. No TLS, no auth, no gzip. Persistent connections stay on.
// If systemd socket activation is present (LISTEN_FDS), that fd is used and
// the process exits after -idle-exit so the next connection starts it again.
package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

// version is printed at start-up, so the log shows which build is running
const version = "2026-12-11d (uploads answered when the gateway stops)"

func main() {
	listen := flag.String("listen", ":80", "listen address when not socket-activated")
	dlDir := flag.String("dir", "/var/www/tr143/downloads", "static download directory")
	// Linux keeps the object in RAM in /dev/shm. Other systems (FreeBSD) have no /dev/shm: /tmp, which is RAM when
	// it is a tmpfs, and otherwise stays in the file cache once read.
	defStream := "/dev/shm/tr143-stream.bin"
	if runtime.GOOS != "linux" {
		defStream = "/tmp/tr143-stream.bin"
	}
	streamPath := flag.String("stream-path", defStream, "file backing the in-RAM test data (Linux: /dev/shm, elsewhere: /tmp)")
	streamSize := flag.String("stream-size", "4GiB", "size of /downloads/stream")
	idle := flag.Duration("idle-exit", 10*time.Minute, "exit after this long with no request (0 disables)")
	uploadStatus := flag.Int("upload-status", 200, "status written after the upload body is fully read")
	uploadIdle := flag.Duration("upload-idle", 2*time.Second, "answer an upload this long after its data stops, even if the body isn't complete (time-based TR-143 uploads stop early)")
	timedMaxStr := flag.String("timed-max", "2000000000", "most bytes one <N>s.bin download sends (WR6895: its counter overflows at 2 GiB)")
	maxFileStr := flag.String("max-file", "20GB", "largest <size>.bin served (bigger names get 404)")
	xferTimeout := flag.Duration("transfer-timeout", 30*time.Minute, "max time for one download or upload body (0 disables)")
	flag.Parse()

	size, err := parseSize(*streamSize)
	if err != nil {
		log.Fatalf("stream-size: %v", err)
	}
	mf, err := parseSize(*maxFileStr)
	if err != nil {
		log.Fatalf("max-file: %v", err)
	}
	maxFile := &mf
	timedMax, err := parseSize(*timedMaxStr)
	if err != nil {
		log.Fatalf("timed-max: %v", err)
	}
	stream, err := buildStream(*streamPath, size)
	if err != nil {
		log.Fatalf("stream: %v", err)
	}
	// Only used to build/validate the file. Each request opens its own handle:
	// handles that share one open file description share one offset, and
	// concurrent downloads then truncate each other.
	stream.Close()
	log.Printf("stream ready: %s (%d bytes)", *streamPath, size)

	if err := os.MkdirAll(*dlDir, 0o755); err != nil {
		log.Fatalf("download dir: %v", err)
	}

	var last, active atomic.Int64
	touch := func() { last.Store(time.Now().UnixNano()) }
	touch()
	// track marks a transfer in flight so idle-exit never kills one, and
	// gives this one transfer its own -transfer-timeout deadline.
	track := func(w http.ResponseWriter) func() {
		touch()
		active.Add(1)
		if *xferTimeout > 0 {
			rc := http.NewResponseController(w)
			_ = rc.SetReadDeadline(time.Now().Add(*xferTimeout))
			_ = rc.SetWriteDeadline(time.Now().Add(*xferTimeout))
		}
		return func() { active.Add(-1); touch() }
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprintf(w, "ok stream=%d\n", size)
	})
	mux.HandleFunc("/downloads/stream", func(w http.ResponseWriter, r *http.Request) {
		defer track(w)()
		serveStream(w, r, *streamPath)
	})
	mux.HandleFunc("/downloads/", func(w http.ResponseWriter, r *http.Request) {
		defer track(w)()
		if serveFile(w, r, *dlDir) {
			return
		}
		name := path.Base(r.URL.Path)
		if secs, limit, ok := secondsFromName(name); ok {
			if limit == 0 {
				limit = timedMax
			}
			if limit > *maxFile {
				http.NotFound(w, r)
				return
			}
			serveTimed(w, r, *streamPath, size, secs, limit, name)
			return
		}
		if n, ok := sizeFromName(name); ok && n <= *maxFile {
			serveSized(w, r, *streamPath, size, n, name)
			return
		}
		http.NotFound(w, r)
	})
	mux.HandleFunc("/uploads/", func(w http.ResponseWriter, r *http.Request) {
		defer track(w)()
		serveUpload(w, r, *uploadStatus, *uploadIdle)
	})

	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		// No server-wide Read/WriteTimeout: a 4 GiB object on a 100 Mbit tier
		// takes ~6 min and would be cut off mid-transfer. Transfers get
		// -transfer-timeout per request instead (see track).
		IdleTimeout:    90 * time.Second,
		MaxHeaderBytes: 1 << 16,
		// Non-nil empty map keeps HTTP/2 off. TR-143 is HTTP/1.0 or 1.1 only.
		TLSNextProto: make(map[string]func(*http.Server, *tls.Conn, http.Handler)),
		ErrorLog:     log.New(os.Stderr, "http: ", log.LstdFlags),
	}

	ln, activated, err := listenOrActivate(*listen)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("tr143-speedtest %s listening on %s socket-activated=%v dir=%s", version, ln.Addr(), activated, *dlDir)

	ctx, stop := signalCtx()
	defer stop()
	// Serve returns as soon as Shutdown starts; wait for Shutdown to drain
	// in-flight transfers before main returns and the process exits.
	done := make(chan struct{})
	go func() {
		defer close(done)
		select {
		case <-ctx.Done():
			sh, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			defer cancel()
			_ = srv.Shutdown(sh)
		case <-idleWait(ctx, *idle, &last, &active):
			log.Printf("idle for %s, exiting", *idle)
			_ = srv.Shutdown(context.Background())
		}
	}()

	err = srv.Serve(ln)
	if err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
	<-done
}

// countingWriter logs how many body bytes actually went out. It forwards
// ReadFrom so the copy from the stream file still uses sendfile.
type countingWriter struct {
	http.ResponseWriter
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.ResponseWriter.Write(p)
	c.n += int64(n)
	return n, err
}

func (c *countingWriter) ReadFrom(r io.Reader) (int64, error) {
	n, err := c.ResponseWriter.(io.ReaderFrom).ReadFrom(r)
	c.n += n
	return n, err
}

func (c *countingWriter) Unwrap() http.ResponseWriter { return c.ResponseWriter }

func serveLogged(w http.ResponseWriter, r *http.Request, f *os.File, name string, mod time.Time) {
	st, err := f.Stat()
	if err != nil {
		http.Error(w, "stat", http.StatusInternalServerError)
		return
	}
	cw := &countingWriter{ResponseWriter: w}
	start := time.Now()
	http.ServeContent(cw, r, name, mod, f)
	if r.Method == http.MethodHead {
		return
	}
	el := time.Since(start)
	mbps := float64(cw.n*8) / el.Seconds() / 1e6
	status := "complete"
	if cw.n < st.Size() && r.Header.Get("Range") == "" {
		status = "SHORT"
	}
	log.Printf("GET %s from %s %d/%d bytes in %s %.0f Mbit/s %s",
		r.URL.Path, r.RemoteAddr, cw.n, st.Size(), el.Round(time.Millisecond), mbps, status)
}

func serveStream(w http.ResponseWriter, r *http.Request, streamPath string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method", http.StatusMethodNotAllowed)
		return
	}
	// A fresh open() gives this request its own file offset. (syscall.Dup
	// shares the offset with every other request: concurrent downloads then
	// move each other's position and get cut short.)
	f, err := os.Open(streamPath)
	if err != nil {
		http.Error(w, "stream", http.StatusInternalServerError)
		return
	}
	defer f.Close()
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Accept-Ranges", "none")
	serveLogged(w, r, f, "stream.bin", time.Time{})
}

// serveFile answers with a real file from dir and returns true, or returns false (nothing written) when there
// is no such file, so the caller can try a <size>.bin name.
func serveFile(w http.ResponseWriter, r *http.Request, dir string) bool {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method", http.StatusMethodNotAllowed)
		return true
	}
	rel := strings.TrimPrefix(path.Clean(r.URL.Path), "/downloads/")
	if rel == "" || rel == "." || strings.Contains(rel, "..") {
		http.NotFound(w, r)
		return true
	}
	full := filepath.Join(dir, filepath.FromSlash(rel))
	f, err := os.Open(full)
	if err != nil {
		return false
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || st.IsDir() {
		return false
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	serveLogged(w, r, f, st.Name(), st.ModTime())
	return true
}

// sizeFromName reads a size from a file name: 2500MB.bin, 1GB.bin, 500M.zip, 104857600.bin.
// KB/MB/GB are powers of 1000; KiB/MiB/GiB (and bare K/M/G) are powers of 1024.
var sizeName = regexp.MustCompile(`^([0-9]{1,15})([kKmMgG](?:i?[bB])?)?\.[A-Za-z0-9]{1,8}$`)

func sizeFromName(name string) (int64, bool) {
	m := sizeName.FindStringSubmatch(name)
	if m == nil {
		return 0, false
	}
	unit := strings.ToLower(m[2])
	if unit == "k" || unit == "kib" {
		unit = "1024"
	}
	var n int64
	var err error
	switch unit {
	case "1024":
		n, err = parseSize(m[1])
		n *= 1024
	case "kb":
		n, err = parseSize(m[1])
		n *= 1000
	default:
		n, err = parseSize(m[1] + unit)
	}
	return n, err == nil && n > 0
}

// serveSized sends n bytes of the in-RAM object as a file called name, looping over the object if n is bigger.
// Each piece goes out with sendfile.
func serveSized(w http.ResponseWriter, r *http.Request, streamPath string, objSize, n int64, name string) {
	f, err := os.Open(streamPath)
	if err != nil {
		http.Error(w, "stream", http.StatusInternalServerError)
		return
	}
	defer f.Close()
	h := w.Header()
	h.Set("Content-Type", "application/octet-stream")
	h.Set("Content-Length", strconv.FormatInt(n, 10))
	h.Set("Content-Disposition", `attachment; filename="`+name+`"`)
	h.Set("Cache-Control", "no-store")
	h.Set("Accept-Ranges", "none")
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodHead {
		return
	}
	cw := &countingWriter{ResponseWriter: w}
	start := time.Now()
	for left := n; left > 0; {
		if _, err := f.Seek(0, io.SeekStart); err != nil {
			break
		}
		piece := left
		if piece > objSize {
			piece = objSize
		}
		sent, err := io.CopyN(cw, f, piece)
		left -= sent
		if err != nil {
			break
		}
	}
	el := time.Since(start)
	status := "complete"
	if cw.n < n {
		status = "SHORT"
	}
	log.Printf("GET %s from %s %d/%d bytes in %s %.0f Mbit/s %s",
		r.URL.Path, r.RemoteAddr, cw.n, n, el.Round(time.Millisecond), float64(cw.n*8)/el.Seconds()/1e6, status)
}

// serveUpload reads and drops the body, then answers. A time-based TR-143 upload (e.g. 12 s) announces a large
// Content-Length, sends for its duration, stops, and waits for the answer: so once data has stopped arriving for
// idle, the upload is answered as finished even though the body is short. Without this the gateway waits out its
// own timeout and reports Error_Timeout.
func serveUpload(w http.ResponseWriter, r *http.Request, status int, idle time.Duration) {
	if r.Method != http.MethodPut && r.Method != http.MethodPost {
		http.Error(w, "method", http.StatusMethodNotAllowed)
		return
	}
	start := time.Now()
	rc := http.NewResponseController(w)
	buf := make([]byte, 1<<20)
	var n int64
	how := "complete"
	for {
		if idle > 0 {
			wait := idle
			if n == 0 {
				wait = 30 * time.Second // allow for a slow start before the first byte
			}
			_ = rc.SetReadDeadline(time.Now().Add(wait))
		}
		k, err := r.Body.Read(buf)
		n += int64(k)
		if err == io.EOF {
			break
		}
		if err != nil {
			var ne net.Error
			if errors.As(err, &ne) && ne.Timeout() && n > 0 {
				how = fmt.Sprintf("stopped early (no data for %s; %s announced)", idle, contentLen(r))
				break
			}
			// the gateway closed its sending side when its time was up: still answer, as the TR-143 test expects
			if n > 0 && (errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, net.ErrClosed) || isReset(err)) {
				how = fmt.Sprintf("stopped early (gateway closed after sending; %s announced; %v)", contentLen(r), err)
				idle = 0
				break
			}
			log.Printf("%s %s from %s discarded %d err %v", r.Method, r.URL.Path, r.RemoteAddr, n, err)
			http.Error(w, "read", http.StatusBadRequest)
			return
		}
	}
	el := time.Since(start)
	if how != "complete" {
		el -= idle // the gateway stopped sending idle ago
	}
	w.Header().Set("Content-Length", "0")
	w.Header().Set("Cache-Control", "no-store")
	if how != "complete" {
		w.Header().Set("Connection", "close") // the rest of the announced body is never coming
	}
	w.WriteHeader(status)
	log.Printf("%s %s from %s %d bytes in %s %.0f Mbit/s %s -> %d", r.Method, r.URL.Path, r.RemoteAddr, n,
		el.Round(time.Millisecond), float64(n*8)/el.Seconds()/1e6, how, status)
}

func isReset(err error) bool {
	return errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE)
}

func contentLen(r *http.Request) string {
	if r.ContentLength < 0 {
		return "no length"
	}
	return strconv.FormatInt(r.ContentLength, 10) + " bytes"
}

func buildStream(path string, size int64) (*os.File, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil && !os.IsExist(err) {
		return nil, err
	}
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		return nil, err
	}
	st, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, err
	}
	if st.Size() == size {
		return f, nil
	}
	if err := f.Truncate(0); err != nil {
		f.Close()
		return nil, err
	}
	block := make([]byte, 1<<20)
	rf, err := os.Open("/dev/urandom")
	if err != nil {
		f.Close()
		return nil, err
	}
	_, rerr := io.ReadFull(rf, block)
	rf.Close()
	if rerr != nil {
		f.Close()
		return nil, rerr
	}
	bw := bufio.NewWriterSize(f, 1<<20)
	var written int64
	for written < size {
		n := int64(len(block))
		if size-written < n {
			n = size - written
		}
		if _, err := bw.Write(block[:n]); err != nil {
			f.Close()
			return nil, err
		}
		written += n
	}
	if err := bw.Flush(); err != nil {
		f.Close()
		return nil, err
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

func listenOrActivate(addr string) (net.Listener, bool, error) {
	pid := strconv.Itoa(os.Getpid())
	if os.Getenv("LISTEN_PID") == pid && os.Getenv("LISTEN_FDS") != "" {
		f := os.NewFile(3, "systemd-listen-fd")
		ln, err := net.FileListener(f)
		f.Close()
		if err != nil {
			return nil, true, err
		}
		return ln, true, nil
	}
	lc := net.ListenConfig{Control: controlTCP}
	ln, err := lc.Listen(context.Background(), "tcp", addr)
	return ln, false, err
}

func controlTCP(network, address string, c syscall.RawConn) error {
	return c.Control(func(fd uintptr) {
		_ = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_TCP, syscall.TCP_NODELAY, 1)
		// No SO_SNDBUF/SO_RCVBUF: setting them turns off kernel buffer
		// autotuning and caps one flow at ~4 MiB per RTT (about 1 Gbit at
		// 30 ms). Let tcp_wmem/tcp_rmem from 99-tr143.conf size them.
	})
}

// idleWait closes the returned channel once no request has started or been
// in flight for idle. It never fires while a transfer is running.
func idleWait(ctx context.Context, idle time.Duration, last, active *atomic.Int64) <-chan struct{} {
	ch := make(chan struct{})
	if idle <= 0 {
		return ch
	}
	go func() {
		t := time.NewTicker(15 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				if active.Load() == 0 && time.Since(time.Unix(0, last.Load())) > idle {
					close(ch)
					return
				}
			}
		}
	}()
	return ch
}

func signalCtx() (context.Context, context.CancelFunc) {
	return signalNotifyContext()
}

func parseSize(s string) (int64, error) {
	s = strings.TrimSpace(strings.ToLower(s))
	mult := int64(1)
	switch {
	case strings.HasSuffix(s, "gib"):
		mult = 1 << 30
		s = strings.TrimSuffix(s, "gib")
	case strings.HasSuffix(s, "gb"):
		mult = 1000 * 1000 * 1000
		s = strings.TrimSuffix(s, "gb")
	case strings.HasSuffix(s, "g"):
		mult = 1 << 30
		s = strings.TrimSuffix(s, "g")
	case strings.HasSuffix(s, "mib"):
		mult = 1 << 20
		s = strings.TrimSuffix(s, "mib")
	case strings.HasSuffix(s, "mb"):
		mult = 1000 * 1000
		s = strings.TrimSuffix(s, "mb")
	case strings.HasSuffix(s, "m"):
		mult = 1 << 20
		s = strings.TrimSuffix(s, "m")
	}
	n, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
	if err != nil {
		return 0, err
	}
	if n <= 0 {
		return 0, fmt.Errorf("size must be > 0")
	}
	return n * mult, nil
}

// <N>s.bin: a download that lasts N seconds (1-60), stopping early at -timed-max bytes. <N>s-<bytes>.bin sets its
// own byte limit instead, up to -max-file (the ACS fills it in per gateway as 12s-{size}.bin).
var timedName = regexp.MustCompile(`^([0-9]{1,2})[sS](?:-([0-9]{1,15}))?\.[A-Za-z0-9]{1,8}$`)

func secondsFromName(name string) (time.Duration, int64, bool) {
	m := timedName.FindStringSubmatch(name)
	if m == nil {
		return 0, 0, false
	}
	n, _ := strconv.Atoi(m[1])
	if n < 1 || n > 60 {
		return 0, 0, false
	}
	var limit int64
	if m[2] != "" {
		limit, _ = strconv.ParseInt(m[2], 10, 64)
		if limit <= 0 {
			return 0, 0, false
		}
	}
	return time.Duration(n) * time.Second, limit, true
}

// serveTimed streams the in-RAM object (looping) for d, or until max bytes, then ends the response. With no
// Content-Length and "Transfer-Encoding: identity", Go sends no chunking and closes the connection after the
// handler returns: the close is the end of the file. Data goes out with sendfile in pieces sized to ~100 ms at the
// rate so far, so the stop lands close to d whatever the line speed.
func serveTimed(w http.ResponseWriter, r *http.Request, streamPath string, objSize int64, d time.Duration, max int64, name string) {
	f, err := os.Open(streamPath)
	if err != nil {
		http.Error(w, "stream", http.StatusInternalServerError)
		return
	}
	defer f.Close()
	h := w.Header()
	h.Set("Content-Type", "application/octet-stream")
	h.Set("Content-Disposition", `attachment; filename="`+name+`"`)
	h.Set("Cache-Control", "no-store")
	h.Set("Accept-Ranges", "none")
	h.Set("Transfer-Encoding", "identity") // no chunking: the body ends when the connection closes
	h.Set("Connection", "close")
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodHead {
		return
	}
	cw := &countingWriter{ResponseWriter: w}
	start := time.Now()
	end := start.Add(d)
	_ = http.NewResponseController(w).SetWriteDeadline(end.Add(5 * time.Second)) // a stalled client can't hold us
	var off int64
	piece := int64(1 << 20)
	why := "time"
	for {
		now := time.Now()
		if !now.Before(end) {
			break
		}
		if cw.n >= max {
			why = "byte limit"
			break
		}
		if el := now.Sub(start).Seconds(); el > 0.05 {
			piece = int64(float64(cw.n) / el * 0.1) // ~100 ms at the rate so far
		}
		if piece < 256<<10 {
			piece = 256 << 10
		} else if piece > 64<<20 {
			piece = 64 << 20
		}
		if piece > max-cw.n {
			piece = max - cw.n
		}
		if off >= objSize {
			off = 0
		}
		if piece > objSize-off {
			piece = objSize - off
		}
		if _, err := f.Seek(off, io.SeekStart); err != nil {
			why = "read error"
			break
		}
		sent, err := io.CopyN(cw, f, piece)
		off += sent
		if err != nil {
			why = "client stopped"
			break
		}
	}
	el := time.Since(start)
	log.Printf("GET %s from %s %d bytes in %s %.0f Mbit/s timed, ended by %s",
		r.URL.Path, r.RemoteAddr, cw.n, el.Round(time.Millisecond), float64(cw.n*8)/el.Seconds()/1e6, why)
}
