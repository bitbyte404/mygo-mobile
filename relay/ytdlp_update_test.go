package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A stand-in yt-dlp: --version says its version, -U notes that it ran.
func fakeYtdlp(t *testing.T, dir, version string) string {
	t.Helper()
	p := filepath.Join(dir, "yt-dlp")
	src := "#!/bin/sh\ncase \"$1\" in\n--version) echo " + version + " ;;\n-U) echo updated >> \"$(dirname \"$0\")/updates\" ;;\nesac\n"
	if err := os.WriteFile(p, []byte(src), 0o755); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestYtdlpUpdaterKeepsACopyInData(t *testing.T) {
	img := t.TempDir()
	bundled := fakeYtdlp(t, img, "2025.01.01")
	data := filepath.Join(t.TempDir(), "bin")
	dst := filepath.Join(data, "yt-dlp")
	prog := &Program{Name: "yt-dlp", path: bundled, paths: []string{bundled}}
	u := &ytdlpUpdater{prog: prog, bundled: bundled, dst: dst, env: []string{"PATH=/usr/bin:/bin"}}
	u.once(context.Background())
	if prog.Path() != dst {
		t.Fatalf("runs %s, want the copy %s", prog.Path(), dst)
	}
	if b, _ := os.ReadFile(filepath.Join(data, "updates")); !strings.Contains(string(b), "updated") {
		t.Error("yt-dlp -U didn't run on the copy")
	}
	if !prog.knownAs(bundled) || !prog.knownAs(dst) {
		t.Error("both paths should stay callable")
	}
	// A copy newer than the image's (updated before) is kept.
	fakeYtdlp(t, data, "2026.06.01")
	u.once(context.Background())
	if v, _ := versionOf(context.Background(), dst, nil); v != "2026.06.01" {
		t.Errorf("the newer copy was replaced: %s", v)
	}
	// An image newer than the copy (a new image) replaces it.
	fakeYtdlp(t, img, "2026.09.09")
	u.once(context.Background())
	if v, _ := versionOf(context.Background(), dst, nil); v != "2026.09.09" {
		t.Errorf("the image's newer yt-dlp didn't replace the copy: %s", v)
	}
}

func TestYtdlpUpdaterFallsBackWhenTheCopyWontRun(t *testing.T) {
	img := t.TempDir()
	bundled := fakeYtdlp(t, img, "2025.01.01")
	// A data folder where nothing can be written.
	ro := filepath.Join(t.TempDir(), "ro")
	os.MkdirAll(ro, 0o500)
	defer os.Chmod(ro, 0o700)
	prog := &Program{Name: "yt-dlp", path: bundled, paths: []string{bundled}}
	u := &ytdlpUpdater{prog: prog, bundled: bundled, dst: filepath.Join(ro, "bin", "yt-dlp")}
	u.once(context.Background())
	if prog.Path() != bundled {
		t.Errorf("runs %s, want the image's", prog.Path())
	}
}
