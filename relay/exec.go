package main

// Programs for plugins: MyGo Music's host.spawn (internal/plugin/host.go),
// run on the relay for apps that can't start programs themselves (phones,
// the browser). A plugin names the programs it may start in plugin.json
// (permissions.process, as on the desktop); the relay runs one only when
//
//   - the plugin is registered (the relay read its plugin.json itself, from
//     GitHub, or from an upload a token holder made), and declares it, by
//     MyGo Music's own matching rule (Programs.Allows), and
//   - it is one of the programs the relay has: RELAY_EXEC names them
//     (yt-dlp, ffmpeg, ffprobe by default), each found on PATH at startup.
//
// Arguments go to the program as its argv, never through a shell. A program
// gets a working folder of its plugin's under RELAY_DATA/exec, a small
// environment (no RELAY_TOKEN), a time limit and a cap on what it may write.
// Exec needs RELAY_TOKEN: a program runs with whatever arguments the plugin
// passes, so only the relay's owner may start one.
//
// The wire, matching host.spawn's process object:
//
//	POST /api/exec {plugin, command, args, stdin?, closeStdin?}
//	  -> 200 application/x-ndjson, one event a line, until the program ends:
//	     {"t":"start","id":"…","pid":123}
//	     {"t":"out","l":"a line of stdout"}      (readLine)
//	     {"t":"err","d":"some stderr"}           (errorOutput keeps the end)
//	     {"t":"exit","code":0,"reason":""}        (wait; reason timeout|output)
//	     {"t":"ping"}                             (every 20 s, for proxies; ignored)
//	  -> or a JSON error before it starts: code permission | not_declared |
//	     unavailable | busy | plugin | exec_off, message as the desktop says it.
//	POST /api/exec/<id>/stdin[?close=1]  body: bytes to write   (write, closeStdin)
//	POST /api/exec/<id>/kill                                    (kill)
//	GET  /api/exec -> {"programs": ["ffmpeg", …]}
//
// Closing the event stream kills the program, as the desktop kills what a
// plugin started when the plugin stops. While a plugin has a program running,
// its fetches and streams may reach the relay's own loopback (where such a
// program serves, as ffmpeg -listen does): the desktop lets a plugin with
// programs reach 127.0.0.1 and localhost for the same reason.

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Program is one the relay may run for plugins.
type Program struct {
	Name string // as plugins name it: yt-dlp

	mu    sync.RWMutex
	path  string   // what runs
	paths []string // absolute paths a plugin may call it by (where the image has it)
}

func (p *Program) Path() string {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.path
}

// SetPath switches what runs (the updated yt-dlp), keeping the paths a plugin
// may name.
func (p *Program) SetPath(path string) {
	p.mu.Lock()
	p.path = path
	p.mu.Unlock()
	p.addPath(path)
}

func (p *Program) addPath(path string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, q := range p.paths {
		if q == path {
			return
		}
	}
	p.paths = append(p.paths, path)
}

func (p *Program) knownAs(abs string) bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	for _, q := range p.paths {
		if q == abs {
			return true
		}
	}
	return false
}

type ExecConfig struct {
	Programs     map[string]*Program // empty: no exec
	Dir          string              // working folders: Dir/<plugin id>
	Timeout      time.Duration       // longest a program may run
	MaxOutput    int64               // most stdout bytes a program may write
	MaxStdin     int64               // most bytes one write may send
	MaxProcs     int                 // programs running at once, in all
	MaxPerPlugin int                 // and for one plugin
	Env          []string            // what programs get (findPrograms/execEnv)
}

func (c *ExecConfig) defaults() {
	if c.Timeout == 0 {
		c.Timeout = time.Hour
	}
	if c.MaxOutput == 0 {
		c.MaxOutput = 64 << 20
	}
	if c.MaxStdin == 0 {
		c.MaxStdin = 1 << 20
	}
	if c.MaxProcs == 0 {
		c.MaxProcs = 16
	}
	if c.MaxPerPlugin == 0 {
		c.MaxPerPlugin = 8
	}
}

// Names lists the programs, sorted.
func (c *ExecConfig) Names() []string {
	out := make([]string, 0, len(c.Programs))
	for n := range c.Programs {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}

// findPrograms looks names up on path (a PATH-style list), as the relay
// starts. Those it can't find are left out, and so reported unavailable.
func findPrograms(names []string, path string) map[string]*Program {
	out := map[string]*Program{}
	for _, n := range names {
		n = strings.TrimSpace(n)
		if n == "" || strings.ContainsAny(n, `/\`) {
			continue
		}
		for _, dir := range filepath.SplitList(path) {
			if dir == "" {
				continue
			}
			p := filepath.Join(dir, n)
			if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() && st.Mode()&0o111 != 0 {
				out[n] = &Program{Name: n, path: p, paths: []string{p}}
				break
			}
		}
	}
	return out
}

// execEnv is the environment programs get: a PATH, a home and caches in their
// plugin's folder, and the relay's proxy settings, so they reach the internet
// the way the relay does. Nothing else of the relay's (its token above all).
func execEnv(path string) []string {
	env := []string{"PATH=" + path, "LANG=C.UTF-8", "LC_ALL=C.UTF-8"}
	for _, k := range []string{"HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "no_proxy", "all_proxy", "TZ"} {
		if v, ok := os.LookupEnv(k); ok {
			env = append(env, k+"="+v)
		}
	}
	return env
}

// allows is MyGo Music's Programs.Allows, on Linux: command (a path already
// resolved from the plugin's folder dir, or a bare name) is one of the
// declared programs. A path only matches a path, a name a name; patterns match
// as filepath.Match does; "*" is any.
func allows(declared []string, dir, command string) bool {
	bare := !strings.ContainsAny(command, `/\`)
	if !bare {
		command = filepath.Clean(command)
	}
	for _, pattern := range declared {
		if pattern == "*" {
			return true
		}
		pattern = filepath.FromSlash(pattern)
		if strings.ContainsAny(pattern, `/\`) == bare {
			continue
		}
		if !bare && !filepath.IsAbs(pattern) {
			pattern = filepath.Join(dir, pattern)
		}
		if ok, _ := filepath.Match(pattern, command); ok {
			return true
		}
	}
	return false
}

// pluginDirOnRelay stands for the plugin's folder, which the relay doesn't
// have: a program named by a path inside it can be declared, but never runs here.
func pluginDirOnRelay(id string) string { return "/mygo-plugins/" + id }

// ---------- running ----------

type execProc struct {
	id, plugin string
	cmd        *exec.Cmd
	stdinMu    sync.Mutex
	stdin      io.WriteCloser
	stdinDone  bool
	kill       func(reason string)
}

type execManager struct {
	mu        sync.Mutex
	procs     map[string]*execProc
	perPlugin map[string]int
}

func newExecManager() *execManager {
	return &execManager{procs: map[string]*execProc{}, perPlugin: map[string]int{}}
}

// Running says how many programs plugin has running.
func (m *execManager) Running(plugin string) int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.perPlugin[plugin]
}

func (m *execManager) add(p *execProc, max, maxPer int) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(m.procs) >= max || m.perPlugin[p.plugin] >= maxPer {
		return false
	}
	m.procs[p.id] = p
	m.perPlugin[p.plugin]++
	return true
}

func (m *execManager) remove(p *execProc) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := m.procs[p.id]; !ok {
		return
	}
	delete(m.procs, p.id)
	if m.perPlugin[p.plugin]--; m.perPlugin[p.plugin] <= 0 {
		delete(m.perPlugin, p.plugin)
	}
}

func (m *execManager) get(id string) (*execProc, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	p, ok := m.procs[id]
	return p, ok
}

// execPing is how often an otherwise quiet event stream says it's alive.
var execPing = 20 * time.Second

type execEvent struct {
	T      string `json:"t"`
	ID     string `json:"id,omitempty"`
	PID    int    `json:"pid,omitempty"`
	Line   string `json:"l,omitempty"`
	Data   string `json:"d,omitempty"`
	Code   *int   `json:"code,omitempty"`
	Reason string `json:"reason,omitempty"`
}

// execHandler serves /api/exec and /api/exec/<id>/<action>.
func (s *Server) execHandler(w http.ResponseWriter, r *http.Request) {
	rest := strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/exec"), "/")
	if s.cfg.Token == "" {
		jsonError(w, 403, "exec_off", "this relay runs no programs: it has no RELAY_TOKEN")
		return
	}
	switch {
	case rest == "" && r.Method == "GET":
		writeJSON(w, 200, map[string]any{"programs": s.exec.Names()})
	case rest == "" && r.Method == "POST":
		s.execStart(w, r)
	case r.Method == "POST":
		id, action, _ := strings.Cut(rest, "/")
		p, ok := s.procs.get(id)
		if !ok {
			jsonError(w, 404, "finished", "os: process already finished")
			return
		}
		switch action {
		case "stdin":
			data, err := io.ReadAll(io.LimitReader(r.Body, s.exec.MaxStdin+1))
			if err != nil {
				jsonError(w, 400, "bad_request", err.Error())
				return
			}
			if int64(len(data)) > s.exec.MaxStdin {
				jsonError(w, 413, "too_big", "too much for one write")
				return
			}
			if err := p.write(data, r.URL.Query().Get("close") == "1"); err != nil {
				jsonError(w, 409, "stdin", err.Error())
				return
			}
			writeJSON(w, 200, map[string]any{"ok": true})
		case "kill":
			p.kill("")
			writeJSON(w, 200, map[string]any{"ok": true})
		default:
			jsonError(w, 404, "not_found", "no such endpoint")
		}
	default:
		jsonError(w, 405, "method", "unsupported")
	}
}

func (p *execProc) write(data []byte, closeAfter bool) error {
	p.stdinMu.Lock()
	defer p.stdinMu.Unlock()
	if p.stdinDone {
		if len(data) == 0 && closeAfter {
			return errors.New("close |1: file already closed")
		}
		return errors.New("write |1: file already closed")
	}
	if len(data) > 0 {
		if _, err := p.stdin.Write(data); err != nil {
			return err
		}
	}
	if closeAfter {
		p.stdinDone = true
		return p.stdin.Close()
	}
	return nil
}

func randomID() string {
	b := make([]byte, 16)
	rand.Read(b)
	return hex.EncodeToString(b)
}

func (s *Server) execStart(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Plugin     string   `json:"plugin"`
		Command    string   `json:"command"`
		Args       []string `json:"args"`
		Stdin      string   `json:"stdin"`
		CloseStdin bool     `json:"closeStdin"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, s.exec.MaxStdin+(1<<20))).Decode(&body); err != nil {
		jsonError(w, 400, "bad_request", "expected {plugin, command, args}")
		return
	}
	e, ok := s.reg.Get(body.Plugin)
	if !ok {
		jsonError(w, 403, "plugin", fmt.Sprintf("plugin %q is not registered with the relay", body.Plugin))
		return
	}
	if len(e.Process) == 0 {
		jsonError(w, 403, "permission", "spawn needs the process permission")
		return
	}
	if body.Command == "" || strings.ContainsRune(body.Command, 0) || len(body.Args) > 4096 {
		jsonError(w, 400, "bad_request", "bad command")
		return
	}
	for _, a := range body.Args {
		if strings.ContainsRune(a, 0) {
			jsonError(w, 400, "bad_request", "an argument holds a NUL")
			return
		}
	}
	// As host.spawn: a path with a slash that isn't absolute is from the
	// plugin's folder.
	dir := pluginDirOnRelay(e.ID)
	command := body.Command
	if !filepath.IsAbs(command) && strings.ContainsAny(command, `/\`) {
		command = filepath.Join(dir, command)
	}
	if !allows(e.Process, dir, command) {
		jsonError(w, 403, "not_declared", fmt.Sprintf("%s isn't one of the programs in the plugin's process permission", body.Command))
		return
	}
	var prog *Program
	if !strings.ContainsAny(command, `/\`) {
		prog = s.exec.Programs[command]
		if prog == nil {
			jsonError(w, 404, "unavailable", fmt.Sprintf("exec: %q: executable file not found in $PATH", command))
			return
		}
	} else {
		for _, p := range s.exec.Programs {
			if p.knownAs(filepath.Clean(command)) {
				prog = p
				break
			}
		}
		if prog == nil {
			jsonError(w, 404, "unavailable", fmt.Sprintf("fork/exec %s: no such file or directory", command))
			return
		}
	}

	work := filepath.Join(s.exec.Dir, e.ID)
	for _, d := range []string{work, filepath.Join(work, "tmp")} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			jsonError(w, 500, "storage", "the relay has no room for programs: "+err.Error())
			return
		}
	}
	ctx, cancel := context.WithTimeout(r.Context(), s.exec.Timeout)
	defer cancel()
	cmd := exec.Command(prog.Path(), body.Args...)
	cmd.Dir = work
	cmd.Env = append(append([]string(nil), s.exec.Env...), "HOME="+work, "TMPDIR="+filepath.Join(work, "tmp"), "XDG_CACHE_HOME="+filepath.Join(work, ".cache"))
	setProcessGroup(cmd)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		jsonError(w, 500, "exec", err.Error())
		return
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		jsonError(w, 500, "exec", err.Error())
		return
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		jsonError(w, 500, "exec", err.Error())
		return
	}
	p := &execProc{id: randomID(), plugin: e.ID, cmd: cmd, stdin: stdin}
	if !s.procs.add(p, s.exec.MaxProcs, s.exec.MaxPerPlugin) {
		jsonError(w, 429, "busy", "the relay is running as many programs as it may; try again later")
		return
	}
	defer s.procs.remove(p)
	if err := cmd.Start(); err != nil {
		jsonError(w, 500, "exec", err.Error())
		return
	}
	var reasonMu sync.Mutex
	reason, exited := "", false
	p.kill = func(why string) {
		reasonMu.Lock()
		defer reasonMu.Unlock()
		if exited {
			return // its pid may be another's by now
		}
		if reason == "" {
			reason = why
		}
		killProcessGroup(cmd)
	}
	log.Printf("exec %s: %s (%d args) pid %d", e.ID, prog.Name, len(body.Args), cmd.Process.Pid)

	// Events go out one at a time, each flushed: the app's readLine and
	// errorOutput follow them as they come.
	h := w.Header()
	h.Set("Content-Type", "application/x-ndjson")
	h.Set("Cache-Control", "no-store")
	h.Set("X-Accel-Buffering", "no") // nginx/openresty: don't hold the stream back
	w.WriteHeader(200)
	flusher, _ := w.(http.Flusher)
	events := make(chan execEvent, 64)
	writerDone := make(chan struct{})
	go func() {
		defer close(writerDone)
		enc := json.NewEncoder(w)
		broken := false
		// A program that serves quietly (ffmpeg -listen -nostats) writes nothing
		// for minutes; a reverse proxy would close the idle stream, and so
		// kill it. A ping now and then keeps it open.
		ping := time.NewTicker(execPing)
		defer ping.Stop()
		send := func(ev execEvent) {
			if broken {
				return
			}
			if err := enc.Encode(ev); err != nil {
				broken = true
				p.kill("")
				return
			}
			// Batch what's already waiting into one flush.
			if len(events) == 0 && flusher != nil {
				flusher.Flush()
			}
		}
		for {
			select {
			case ev, ok := <-events:
				if !ok {
					return
				}
				send(ev)
			case <-ping.C:
				send(execEvent{T: "ping"})
			}
		}
	}()
	events <- execEvent{T: "start", ID: p.id, PID: cmd.Process.Pid}

	// What the app wrote before the program started.
	if body.Stdin != "" || body.CloseStdin {
		go func() {
			if err := p.write([]byte(body.Stdin), body.CloseStdin); err != nil {
				log.Printf("exec %s: stdin: %v", e.ID, err)
			}
		}()
	}

	var pipes sync.WaitGroup
	pipes.Add(2)
	go func() { // stdout, a line at a time, as readLine has it
		defer pipes.Done()
		sc := bufio.NewScanner(stdout)
		sc.Buffer(make([]byte, 64*1024), 64*1024*1024)
		var total int64
		for sc.Scan() {
			line := sc.Text()
			total += int64(len(line)) + 1
			if total > s.exec.MaxOutput {
				p.kill("output")
				break
			}
			events <- execEvent{T: "out", Line: line}
		}
		io.Copy(io.Discard, stdout)
	}()
	go func() { // stderr as it comes; the app keeps its end
		defer pipes.Done()
		buf := make([]byte, 16<<10)
		var total int64
		for {
			n, err := stderr.Read(buf)
			if n > 0 {
				total += int64(n)
				if total <= s.exec.MaxOutput {
					events <- execEvent{T: "err", Data: strings.ToValidUTF8(string(buf[:n]), "\uFFFD")}
				}
			}
			if err != nil {
				return
			}
		}
	}()
	go func() {
		<-ctx.Done()
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			p.kill("timeout")
		} else {
			p.kill("") // the app went away
		}
	}()
	pipes.Wait()
	werr := cmd.Wait()
	code := 0
	var exit *exec.ExitError
	if errors.As(werr, &exit) {
		code = exit.ExitCode()
	}
	reasonMu.Lock()
	why := reason
	exited = true
	reasonMu.Unlock()
	events <- execEvent{T: "exit", Code: &code, Reason: why}
	close(events)
	<-writerDone
	// Its stdin may be held by a write still waiting on the program.
	p.stdinMu.Lock()
	p.stdinDone = true
	p.stdinMu.Unlock()
}

// ---------- the relay's own loopback, for what programs serve ----------

func isLoopbackHost(h string) bool {
	h = strings.ToLower(strings.Trim(strings.TrimSuffix(h, "."), "[]"))
	if h == "localhost" {
		return true
	}
	ip := net.ParseIP(h)
	return ip != nil && ip.IsLoopback()
}

// loopbackAllowed says whether plugin may reach u on the relay's loopback:
// while it has a program running there, and never the relay's own port.
func (s *Server) loopbackAllowed(plugin string, u interface {
	Hostname() string
	Port() string
}) error {
	e, ok := s.reg.Get(plugin)
	if !ok || len(e.Process) == 0 {
		return errors.New("webapi: host " + strings.ToLower(u.Hostname()) + " is not allowed")
	}
	if s.procs.Running(plugin) == 0 {
		return errors.New("fetch failed: nothing of the plugin's is running on the relay at " + u.Hostname())
	}
	if p := u.Port(); p == "" || p == s.cfg.ListenPort {
		return errors.New("webapi: that port is the relay's own")
	}
	return nil
}
