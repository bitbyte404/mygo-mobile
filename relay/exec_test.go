package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fakePrograms writes small programs into a folder and answers it.
func fakePrograms(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	progs := map[string]string{
		// Prints each argument on a line of its own, as it got it.
		"echoargs": "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done\necho done >&2\n",
		// Copies stdin to stdout.
		"cat2":       "#!/bin/sh\nexec cat\n",
		"sleeper":    "#!/bin/sh\necho started\nexec sleep 30\n",
		"flood":      "#!/bin/sh\nwhile :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; done\n",
		"fail3":      "#!/bin/sh\necho 'ERROR: nope' >&2\nexit 3\n",
		"envdump":    "#!/bin/sh\nenv\npwd\n",
		"undeclared": "#!/bin/sh\necho hi\n",
	}
	for name, src := range progs {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(src), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func newExecServer(t *testing.T, token string, process []string, mod func(*ExecConfig)) *Server {
	t.Helper()
	bin := fakePrograms(t)
	cfg := Config{Token: token, AllowPrivate: true, ListenPort: "8080"}
	cfg.Exec = ExecConfig{
		Programs: findPrograms([]string{"echoargs", "cat2", "sleeper", "flood", "fail3", "envdump", "undeclared", "missing"}, bin),
		Dir:      t.TempDir(),
		Env:      execEnv(bin + ":/usr/bin:/bin"),
	}
	if mod != nil {
		mod(&cfg.Exec)
	}
	reg, _ := NewRegistry("")
	s := NewServer(cfg, reg, http.DefaultTransport, false)
	m := map[string]any{"id": "p", "permissions": map[string]any{"network": []string{"api.example.com"}, "process": process}}
	b, _ := json.Marshal(m)
	e, err := entryFromManifest(b)
	if err != nil {
		t.Fatal(err)
	}
	s.reg.Put(e)
	return s
}

type execResult struct {
	status int
	errMsg string
	code   string
	events []execEvent
}

func (r execResult) lines() []string {
	var out []string
	for _, e := range r.events {
		if e.T == "out" {
			out = append(out, e.Line)
		}
	}
	return out
}

func (r execResult) stderr() string {
	var b strings.Builder
	for _, e := range r.events {
		if e.T == "err" {
			b.WriteString(e.Data)
		}
	}
	return b.String()
}

func (r execResult) exit() (int, string, bool) {
	for _, e := range r.events {
		if e.T == "exit" && e.Code != nil {
			return *e.Code, e.Reason, true
		}
	}
	return 0, "", false
}

// runExec starts a program through a real HTTP server (streaming needs one).
func runExec(t *testing.T, ts *httptest.Server, token string, body map[string]any) execResult {
	t.Helper()
	b, _ := json.Marshal(body)
	req, _ := http.NewRequest("POST", ts.URL+"/api/exec", strings.NewReader(string(b)))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	out := execResult{status: res.StatusCode}
	if res.StatusCode != 200 {
		var j map[string]string
		json.NewDecoder(res.Body).Decode(&j)
		out.errMsg, out.code = j["error"], j["code"]
		return out
	}
	sc := bufio.NewScanner(res.Body)
	sc.Buffer(make([]byte, 1<<20), 1<<26)
	for sc.Scan() {
		var e execEvent
		if err := json.Unmarshal(sc.Bytes(), &e); err != nil {
			t.Fatalf("bad event %q: %v", sc.Text(), err)
		}
		out.events = append(out.events, e)
	}
	return out
}

func TestAllowsMatchesUpstream(t *testing.T) {
	dir := "/plugins/x"
	cases := []struct {
		declared []string
		command  string
		want     bool
	}{
		{[]string{"ffmpeg"}, "ffmpeg", true},
		{[]string{"ffmpeg"}, "ffprobe", false},
		{[]string{"ffmpeg"}, "/usr/bin/ffmpeg", false}, // a name only matches a name
		{[]string{"/usr/local/bin/ffmpeg"}, "/usr/local/bin/ffmpeg", true},
		{[]string{"/usr/local/bin/ffmpeg"}, "ffmpeg", false}, // a path only a path
		{[]string{"/usr/local/bin/ffmpeg"}, "/usr/local/bin/../bin/ffmpeg", true},
		{[]string{"bin/helper-*"}, "/plugins/x/bin/helper-linux", true},
		{[]string{"bin/helper-*"}, "/plugins/x/bin/sub/helper-linux", false},
		{[]string{"yt-*"}, "yt-dlp", true},
		{[]string{"*"}, "anything", true},
		{nil, "ffmpeg", false},
	}
	for _, c := range cases {
		if got := allows(c.declared, dir, c.command); got != c.want {
			t.Errorf("allows(%v, %q) = %v, want %v", c.declared, c.command, got, c.want)
		}
	}
}

func TestManifestProcessPermission(t *testing.T) {
	for _, tc := range []struct {
		json string
		want []string
	}{
		{`{"id":"a","permissions":{"process":["ffmpeg","yt-dlp"]}}`, []string{"ffmpeg", "yt-dlp"}},
		{`{"id":"a","permissions":{"process":true}}`, []string{"*"}},
		{`{"id":"a","permissions":{"process":false}}`, nil},
		{`{"id":"a","permissions":{}}`, nil},
	} {
		e, err := entryFromManifest([]byte(tc.json))
		if err != nil {
			t.Fatal(err)
		}
		if strings.Join(e.Process, ",") != strings.Join(tc.want, ",") {
			t.Errorf("%s: %v", tc.json, e.Process)
		}
	}
	if _, err := entryFromManifest([]byte(`{"id":"a","permissions":{"process":"ffmpeg"}}`)); err == nil {
		t.Error("a string isn't a process permission")
	}
}

func TestExecDeclarationAndAllowlist(t *testing.T) {
	s := newExecServer(t, "tok", []string{"echoargs", "missing-on-relay", "/usr/local/bin/echoargs", "bin/helper"}, nil)
	ts := httptest.NewServer(s)
	defer ts.Close()

	// Not declared by the plugin: refused, in the desktop's words.
	r := runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "undeclared"})
	if r.status != 403 || r.code != "not_declared" || r.errMsg != "undeclared isn't one of the programs in the plugin's process permission" {
		t.Errorf("undeclared: %+v", r)
	}
	// Declared, but the relay doesn't have it.
	r = runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "missing-on-relay"})
	if r.status != 404 || r.code != "unavailable" || r.errMsg != `exec: "missing-on-relay": executable file not found in $PATH` {
		t.Errorf("missing: %+v", r)
	}
	// Declared by a path where the relay doesn't keep it.
	r = runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "/usr/local/bin/echoargs"})
	if r.status != 404 || r.code != "unavailable" || !strings.HasPrefix(r.errMsg, "fork/exec /usr/local/bin/echoargs") {
		t.Errorf("path: %+v", r)
	}
	// A helper in the plugin's own folder never runs on the relay.
	r = runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "bin/helper"})
	if r.status != 404 || r.code != "unavailable" {
		t.Errorf("plugin helper: %+v", r)
	}
	// Unregistered plugin.
	r = runExec(t, ts, "tok", map[string]any{"plugin": "nope", "command": "echoargs"})
	if r.status != 403 || r.code != "plugin" {
		t.Errorf("unregistered: %+v", r)
	}
	// No token: no programs.
	r = runExec(t, ts, "", map[string]any{"plugin": "p", "command": "echoargs"})
	if r.status != 401 {
		t.Errorf("no token: %+v", r)
	}
	// The programs list.
	req, _ := http.NewRequest("GET", ts.URL+"/api/exec", nil)
	req.Header.Set("Authorization", "Bearer tok")
	res, _ := http.DefaultClient.Do(req)
	var list struct{ Programs []string }
	json.NewDecoder(res.Body).Decode(&list)
	res.Body.Close()
	if !strings.Contains(strings.Join(list.Programs, ","), "echoargs") || strings.Contains(strings.Join(list.Programs, ","), "missing") {
		t.Errorf("programs: %v", list.Programs)
	}
}

func TestExecNeedsProcessPermissionAndToken(t *testing.T) {
	s := newExecServer(t, "tok", nil, nil)
	ts := httptest.NewServer(s)
	defer ts.Close()
	r := runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "echoargs"})
	if r.status != 403 || r.code != "permission" || r.errMsg != "spawn needs the process permission" {
		t.Errorf("no permission: %+v", r)
	}
	open := newExecServer(t, "", []string{"echoargs"}, nil)
	ts2 := httptest.NewServer(open)
	defer ts2.Close()
	r = runExec(t, ts2, "", map[string]any{"plugin": "p", "command": "echoargs"})
	if r.status != 403 || r.code != "exec_off" {
		t.Errorf("tokenless relay must run nothing: %+v", r)
	}
}

func TestExecArgvNoShell(t *testing.T) {
	s := newExecServer(t, "tok", []string{"echoargs", "fail3"}, nil)
	ts := httptest.NewServer(s)
	defer ts.Close()
	args := []string{"a b", "; rm -rf /", "$(id)", "`id`", "it's", "", "--x=\"y\""}
	r := runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "echoargs", "args": args})
	if r.status != 200 {
		t.Fatalf("%+v", r)
	}
	if got := r.lines(); strings.Join(got, "|") != strings.Join(args, "|") {
		t.Errorf("argv: %q", got)
	}
	if r.events[0].T != "start" || r.events[0].PID == 0 || len(r.events[0].ID) != 32 {
		t.Errorf("start: %+v", r.events[0])
	}
	if code, _, ok := r.exit(); !ok || code != 0 || r.stderr() != "done\n" {
		t.Errorf("exit %d %v, stderr %q", code, ok, r.stderr())
	}
	r = runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "fail3"})
	if code, _, _ := r.exit(); code != 3 || !strings.Contains(r.stderr(), "ERROR: nope") {
		t.Errorf("fail3: %d %q", code, r.stderr())
	}
}

func TestExecStdinAndEnvironment(t *testing.T) {
	s := newExecServer(t, "tok", []string{"cat2", "envdump"}, nil)
	ts := httptest.NewServer(s)
	defer ts.Close()
	r := runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "cat2", "stdin": "one\ntwo\n", "closeStdin": true})
	if strings.Join(r.lines(), ",") != "one,two" {
		t.Errorf("stdin: %+v", r.events)
	}
	os.Setenv("RELAY_TOKEN", "must-not-leak")
	defer os.Unsetenv("RELAY_TOKEN")
	r = runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "envdump", "closeStdin": true})
	all := strings.Join(r.lines(), "\n")
	if strings.Contains(all, "must-not-leak") || strings.Contains(all, "tok") && strings.Contains(all, "RELAY") {
		t.Errorf("the token reached the program:\n%s", all)
	}
	if !strings.Contains(all, "HOME="+filepath.Join(s.exec.Dir, "p")) || !strings.HasSuffix(all, filepath.Join(s.exec.Dir, "p")) {
		t.Errorf("working folder:\n%s", all)
	}
}

func TestExecWriteLaterAndKill(t *testing.T) {
	s := newExecServer(t, "tok", []string{"cat2", "sleeper"}, nil)
	ts := httptest.NewServer(s)
	defer ts.Close()
	post := func(path, body string) int {
		req, _ := http.NewRequest("POST", ts.URL+path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer tok")
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		return res.StatusCode
	}
	// Stream events as they come, writing to stdin after the start.
	b, _ := json.Marshal(map[string]any{"plugin": "p", "command": "cat2"})
	req, _ := http.NewRequest("POST", ts.URL+"/api/exec", strings.NewReader(string(b)))
	req.Header.Set("Authorization", "Bearer tok")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	sc := bufio.NewScanner(res.Body)
	next := func() execEvent {
		if !sc.Scan() {
			t.Fatal("stream ended")
		}
		var e execEvent
		json.Unmarshal(sc.Bytes(), &e)
		return e
	}
	start := next()
	if st := post("/api/exec/"+start.ID+"/stdin", "hello\n"); st != 200 {
		t.Fatalf("write: %d", st)
	}
	if e := next(); e.T != "out" || e.Line != "hello" {
		t.Fatalf("echo: %+v", e)
	}
	if st := post("/api/exec/"+start.ID+"/stdin?close=1", ""); st != 200 {
		t.Fatalf("close: %d", st)
	}
	if e := next(); e.T != "exit" || *e.Code != 0 {
		t.Fatalf("exit after close: %+v", e)
	}
	res.Body.Close()
	time.Sleep(50 * time.Millisecond)
	if st := post("/api/exec/"+start.ID+"/stdin", "late"); st != 404 {
		t.Errorf("write after exit: %d", st)
	}

	// Kill.
	b, _ = json.Marshal(map[string]any{"plugin": "p", "command": "sleeper"})
	req, _ = http.NewRequest("POST", ts.URL+"/api/exec", strings.NewReader(string(b)))
	req.Header.Set("Authorization", "Bearer tok")
	res, _ = http.DefaultClient.Do(req)
	sc = bufio.NewScanner(res.Body)
	start = next()
	if e := next(); e.Line != "started" {
		t.Fatalf("%+v", e)
	}
	if s.procs.Running("p") != 1 {
		t.Errorf("running: %d", s.procs.Running("p"))
	}
	t0 := time.Now()
	if st := post("/api/exec/"+start.ID+"/kill", ""); st != 200 {
		t.Fatalf("kill: %d", st)
	}
	e := next()
	if e.T != "exit" || *e.Code != -1 || time.Since(t0) > 5*time.Second {
		t.Errorf("killed: %+v", e)
	}
	res.Body.Close()
}

func TestExecTimeoutAndOutputCap(t *testing.T) {
	s := newExecServer(t, "tok", []string{"sleeper", "flood"}, func(c *ExecConfig) {
		c.Timeout = 300 * time.Millisecond
		c.MaxOutput = 10000
	})
	ts := httptest.NewServer(s)
	defer ts.Close()
	t0 := time.Now()
	r := runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "sleeper"})
	code, reason, ok := r.exit()
	if !ok || code != -1 || reason != "timeout" || time.Since(t0) > 5*time.Second {
		t.Errorf("timeout: %d %q %v after %v", code, reason, ok, time.Since(t0))
	}
	r = runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "flood"})
	code, reason, _ = r.exit()
	n := 0
	for _, l := range r.lines() {
		n += len(l) + 1
	}
	if reason != "output" || code != -1 || n > 10000 {
		t.Errorf("output cap: code %d reason %q bytes %d", code, reason, n)
	}
}

func TestExecDisconnectKills(t *testing.T) {
	s := newExecServer(t, "tok", []string{"sleeper"}, nil)
	ts := httptest.NewServer(s)
	defer ts.Close()
	b, _ := json.Marshal(map[string]any{"plugin": "p", "command": "sleeper"})
	req, _ := http.NewRequest("POST", ts.URL+"/api/exec", strings.NewReader(string(b)))
	req.Header.Set("Authorization", "Bearer tok")
	res, _ := http.DefaultClient.Do(req)
	br := bufio.NewReader(res.Body)
	br.ReadString('\n')
	br.ReadString('\n')
	res.Body.Close()
	deadline := time.Now().Add(5 * time.Second)
	for s.procs.Running("p") > 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if n := s.procs.Running("p"); n != 0 {
		t.Errorf("still running after the app went away: %d", n)
	}
}

func TestExecPingsAQuietStream(t *testing.T) {
	old := execPing
	execPing = 50 * time.Millisecond
	defer func() { execPing = old }()
	s := newExecServer(t, "tok", []string{"sleeper"}, nil)
	ts := httptest.NewServer(s)
	defer ts.Close()
	b, _ := json.Marshal(map[string]any{"plugin": "p", "command": "sleeper"})
	req, _ := http.NewRequest("POST", ts.URL+"/api/exec", strings.NewReader(string(b)))
	req.Header.Set("Authorization", "Bearer tok")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	sc := bufio.NewScanner(res.Body)
	pings := 0
	for i := 0; i < 6 && sc.Scan(); i++ {
		if strings.Contains(sc.Text(), `"ping"`) {
			pings++
		}
	}
	if pings < 2 {
		t.Errorf("pings: %d", pings)
	}
}

func TestExecConcurrencyLimit(t *testing.T) {
	s := newExecServer(t, "tok", []string{"sleeper"}, func(c *ExecConfig) { c.MaxPerPlugin = 1 })
	ts := httptest.NewServer(s)
	defer ts.Close()
	b, _ := json.Marshal(map[string]any{"plugin": "p", "command": "sleeper"})
	req, _ := http.NewRequest("POST", ts.URL+"/api/exec", strings.NewReader(string(b)))
	req.Header.Set("Authorization", "Bearer tok")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	bufio.NewReader(res.Body).ReadString('\n')
	r := runExec(t, ts, "tok", map[string]any{"plugin": "p", "command": "sleeper"})
	if r.status != 429 || r.code != "busy" {
		t.Errorf("second program: %+v", r)
	}
}

// What a program serves on the relay's loopback (ffmpeg -listen) is reachable
// through /stream and /relay for its plugin while the program runs, and only then.
func TestLoopbackWhileProgramRuns(t *testing.T) {
	s := newExecServer(t, "tok", []string{"sleeper"}, nil)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	served := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/octet-stream")
		io.WriteString(w, "ID3audio")
	})}
	go served.Serve(ln)
	defer served.Close()
	local := "http://" + ln.Addr().String() + "/"
	stream := func(plugin, target string) *httptest.ResponseRecorder {
		r := httptest.NewRequest("GET", "/stream?plugin="+plugin+"&url="+url.QueryEscape(target), nil)
		r.Header.Set("Authorization", "Bearer tok")
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		return w
	}
	if w := stream("p", local); w.Code != 403 {
		t.Errorf("no program running: %d", w.Code)
	}
	ts := httptest.NewServer(s)
	defer ts.Close()
	b, _ := json.Marshal(map[string]any{"plugin": "p", "command": "sleeper"})
	req, _ := http.NewRequest("POST", ts.URL+"/api/exec", strings.NewReader(string(b)))
	req.Header.Set("Authorization", "Bearer tok")
	res, _ := http.DefaultClient.Do(req)
	bufio.NewReader(res.Body).ReadString('\n')
	if w := stream("p", local); w.Code != 200 || w.Body.String() != "ID3audio" {
		t.Errorf("while running: %d %s", w.Code, w.Body)
	}
	if w := stream("p", "http://localhost:8080/api/plugins"); w.Code != 403 {
		t.Errorf("the relay's own port: %d", w.Code)
	}
	if w := stream("other", local); w.Code != 403 {
		t.Errorf("another plugin: %d", w.Code)
	}
	// fetch through /relay too
	rr := relayReq("GET", local, "p", nil, "")
	rr.Header.Set("Authorization", "Bearer tok")
	w := httptest.NewRecorder()
	s.ServeHTTP(w, rr)
	if w.Code != 200 || w.Body.String() != "ID3audio" || w.Header().Get("X-Relay-Status") != "200" {
		t.Errorf("relay fetch: %d %s", w.Code, w.Body)
	}
	res.Body.Close()
	deadline := time.Now().Add(5 * time.Second)
	for s.procs.Running("p") > 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if w := stream("p", local); w.Code != 403 {
		t.Errorf("after the program ended: %d", w.Code)
	}
}

func TestDeviceTokens(t *testing.T) {
	s := newExecServer(t, "master", []string{"echoargs"}, nil)
	pair := func(auth string) (int, map[string]any) {
		r := httptest.NewRequest("POST", "/api/pair", nil)
		if auth != "" {
			r.Header.Set("Authorization", "Bearer "+auth)
		}
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		var j map[string]any
		json.Unmarshal(w.Body.Bytes(), &j)
		return w.Code, j
	}
	if code, _ := pair(""); code != 401 {
		t.Fatalf("pair without a session: %d", code)
	}
	code, j := pair("master")
	tok, _ := j["token"].(string)
	if code != 200 || !strings.HasPrefix(tok, "mgd1.") || strings.Contains(tok, "master") {
		t.Fatalf("pair: %d %v", code, j)
	}
	status := func(auth string) map[string]any {
		r := httptest.NewRequest("GET", "/api/status", nil)
		r.Header.Set("Authorization", "Bearer "+auth)
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		var st map[string]any
		json.Unmarshal(w.Body.Bytes(), &st)
		return st
	}
	st := status(tok)
	if st["authenticated"] != true || !strings.Contains(fmt.Sprint(st["programs"]), "echoargs") {
		t.Errorf("device token: %v", st)
	}
	flip := "0"
	if strings.HasSuffix(tok, "0") {
		flip = "1"
	}
	for _, bad := range []string{tok[:len(tok)-1] + flip, "mgd1.short.abc", tok + "x", "mgd1." + strings.Repeat("a", 22)} {
		if status(bad)["authenticated"] == true {
			t.Errorf("accepted %q", bad)
		}
	}
	// Another relay token signs every device out.
	s.cfg.Token = "rotated"
	if status(tok)["authenticated"] == true {
		t.Error("a device token outlived RELAY_TOKEN")
	}
}

func TestFindPrograms(t *testing.T) {
	dir := fakePrograms(t)
	os.WriteFile(filepath.Join(dir, "notexec"), []byte("x"), 0o644)
	ps := findPrograms([]string{"echoargs", "notexec", "nothere", "../echoargs"}, "/nonexistent:"+dir)
	if len(ps) != 1 || ps["echoargs"] == nil || ps["echoargs"].Path() != filepath.Join(dir, "echoargs") {
		t.Errorf("%v", ps)
	}
}
