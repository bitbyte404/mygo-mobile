// Command mygo-relay serves MyGo 音乐's web build and relays its plugins'
// network traffic (fetch, audio streams, cover art) under an allowlist made
// of the installed plugins' declared hosts. See docs/WEB.md.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func env(k, def string) string {
	if v := strings.TrimSpace(os.Getenv(k)); v != "" {
		return v
	}
	return def
}

func list(k string) []string {
	var out []string
	for _, s := range strings.Split(os.Getenv(k), ",") {
		if s = strings.TrimSpace(s); s != "" {
			out = append(out, s)
		}
	}
	return out
}

func duration(k string, def time.Duration) time.Duration {
	if d, err := time.ParseDuration(strings.TrimSpace(os.Getenv(k))); err == nil && d > 0 {
		return d
	}
	return def
}

func number(k string, def int) int {
	if n, err := strconv.Atoi(strings.TrimSpace(os.Getenv(k))); err == nil && n > 0 {
		return n
	}
	return def
}

func truthy(k string) bool {
	switch strings.ToLower(os.Getenv(k)) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

func main() {
	health := flag.Bool("healthcheck", false, "probe the running relay's /healthz and exit 0 when it answers (for container health checks)")
	flag.Parse()
	addr := env("LISTEN", ":8080")
	if *health {
		_, port, err := net.SplitHostPort(addr)
		if err != nil {
			port = "8080"
		}
		c := &http.Client{Timeout: 3 * time.Second}
		res, err := c.Get("http://127.0.0.1:" + port + "/healthz")
		if err != nil || res.StatusCode != 200 {
			fmt.Fprintln(os.Stderr, "unhealthy:", err)
			os.Exit(1)
		}
		os.Exit(0)
	}

	cfg := Config{
		Token:        os.Getenv("RELAY_TOKEN"),
		Repos:        list("RELAY_REPOS"),
		MediaHosts:   list("RELAY_MEDIA_HOSTS"),
		AllowUpload:  truthy("RELAY_ALLOW_MANIFEST_UPLOAD"),
		AllowPrivate: truthy("RELAY_ALLOW_PRIVATE"),
		SecureCookie: truthy("RELAY_SECURE_COOKIE"),
		StaticDir:    env("RELAY_STATIC", "web"),
	}
	for _, h := range cfg.MediaHosts {
		if err := validPattern(h); err != nil {
			log.Fatalf("RELAY_MEDIA_HOSTS: %v", err)
		}
	}
	dataDir := env("RELAY_DATA", "data")
	if _, port, err := net.SplitHostPort(addr); err == nil {
		cfg.ListenPort = port
	}
	// Programs for plugins (exec.go): RELAY_EXEC names them ("off" for none),
	// looked up with RELAY_DATA/bin (the updated yt-dlp) first.
	binDir, _ := filepath.Abs(filepath.Join(dataDir, "bin"))
	execPath := binDir + string(os.PathListSeparator) + env("PATH", "/usr/local/bin:/usr/bin:/bin")
	names := []string{"yt-dlp", "ffmpeg", "ffprobe"}
	if v, ok := os.LookupEnv("RELAY_EXEC"); ok {
		names = list("RELAY_EXEC")
		if l := strings.ToLower(strings.TrimSpace(v)); l == "off" || l == "none" || l == "0" {
			names = nil
		}
	}
	execDir, _ := filepath.Abs(filepath.Join(dataDir, "exec"))
	cfg.Exec = ExecConfig{
		Programs:  findPrograms(names, execPath),
		Dir:       execDir,
		Timeout:   duration("RELAY_EXEC_TIMEOUT", time.Hour),
		MaxOutput: int64(number("RELAY_EXEC_MAX_OUTPUT", 64<<20)),
		MaxProcs:  number("RELAY_EXEC_MAX_PROCS", 16),
		Env:       execEnv(execPath),
	}
	reg, err := NewRegistry(filepath.Join(dataDir, "plugins.json"))
	if err != nil {
		log.Fatal(err)
	}
	rt, proxied := newTransport(cfg, net.DefaultResolver)
	s := NewServer(cfg, reg, rt, proxied)
	if cfg.Token == "" {
		log.Printf("WARNING: RELAY_TOKEN is not set; anyone who can reach %s can use the relay (for the registered plugins' hosts only)", addr)
	}
	if cfg.AllowPrivate {
		log.Printf("WARNING: RELAY_ALLOW_PRIVATE is set; requests may reach private addresses")
	}
	srv := &http.Server{Addr: addr, Handler: s, ReadHeaderTimeout: 20 * time.Second, IdleTimeout: 120 * time.Second}
	go func() {
		ch := make(chan os.Signal, 1)
		signal.Notify(ch, os.Interrupt, syscall.SIGTERM)
		<-ch
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		srv.Shutdown(ctx)
	}()
	log.Printf("mygo-relay %s listening on %s (static %s, data %s, plugins %d, proxy %v)", version, addr, cfg.StaticDir, dataDir, len(reg.List()), proxied)
	switch {
	case len(cfg.Exec.Programs) == 0:
		log.Printf("programs for plugins: none")
	case cfg.Token == "":
		log.Printf("programs for plugins: off (they need RELAY_TOKEN); found %v", cfg.Exec.Names())
	default:
		log.Printf("programs for plugins: %v", cfg.Exec.Names())
	}
	if p := cfg.Exec.Programs["yt-dlp"]; p != nil && cfg.Token != "" && os.Getenv("RELAY_YTDLP_UPDATE") != "0" {
		// The image's own, beside the copy kept in the data folder (which
		// PATH finds first once it's there).
		u := &ytdlpUpdater{prog: p, dst: filepath.Join(binDir, "yt-dlp"), env: cfg.Exec.Env, interval: 24 * time.Hour}
		if b := findPrograms([]string{"yt-dlp"}, env("PATH", "/usr/local/bin:/usr/bin:/bin"))["yt-dlp"]; b != nil && b.Path() != u.dst {
			u.bundled = b.Path()
			p.addPath(u.bundled) // plugins may call it by either path
		}
		go u.run(context.Background())
	}
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
