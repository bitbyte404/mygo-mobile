package main

// yt-dlp goes out of date within weeks as sites change, so the relay keeps
// its own copy up to date: the image's yt-dlp is copied to RELAY_DATA/bin
// (the image itself is read-only) and updated there with yt-dlp's own
// updater (-U, which checks the release's SHA2-256SUMS), when the relay
// starts and once a day. Should the copy fail to run (a data folder mounted
// noexec, say), the image's own yt-dlp stays in use.

import (
	"bytes"
	"context"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

type ytdlpUpdater struct {
	prog     *Program
	bundled  string // the image's yt-dlp
	dst      string // RELAY_DATA/bin/yt-dlp
	env      []string
	interval time.Duration
	hasTmp   bool
}

func versionOf(ctx context.Context, path string, env []string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, "--version")
	cmd.Env = env
	var out bytes.Buffer
	cmd.Stdout = &out
	if err := cmd.Run(); err != nil {
		return "", err
	}
	return strings.TrimSpace(out.String()), nil
}

func copyExecutable(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	tmp := dst + ".part"
	out, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	if err := out.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, dst)
}

// once brings the copy up to date and switches the program to it.
func (u *ytdlpUpdater) once(ctx context.Context) {
	// yt-dlp's build unpacks itself into a temporary folder, which a
	// read-only container doesn't have but the data folder does.
	tmp := filepath.Join(filepath.Dir(u.dst), ".tmp")
	if err := os.MkdirAll(tmp, 0o700); err == nil && !u.hasTmp {
		u.env = append(append([]string(nil), u.env...), "TMPDIR="+tmp, "HOME="+filepath.Dir(u.dst))
		u.hasTmp = true
	}
	haveV, err := versionOf(ctx, u.dst, u.env)
	bundledV := ""
	if u.bundled != "" { // else there is only the copy, updated in place
		if bundledV, err = versionOf(ctx, u.bundled, u.env); err != nil {
			log.Printf("yt-dlp: the image's copy doesn't run: %v", err)
			return
		}
		// Versions are dates (2025.10.22), so they compare as text.
		if haveV == "" || haveV < bundledV {
			if err := copyExecutable(u.bundled, u.dst); err != nil {
				log.Printf("yt-dlp: can't keep a copy in %s: %v", filepath.Dir(u.dst), err)
				return
			}
		}
	}
	uctx, cancel := context.WithTimeout(ctx, 3*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(uctx, u.dst, "-U")
	cmd.Env = u.env
	out, err := cmd.CombinedOutput()
	if err != nil {
		log.Printf("yt-dlp: update failed: %v: %s", err, strings.TrimSpace(lastLine(string(out))))
	}
	v, err := versionOf(ctx, u.dst, u.env)
	if err != nil {
		if u.bundled != "" {
			log.Printf("yt-dlp: the updated copy doesn't run (%v); using the image's %s", err, bundledV)
			u.prog.SetPath(u.bundled)
		}
		return
	}
	if u.prog.Path() != u.dst || v != haveV {
		log.Printf("yt-dlp %s (%s)", v, u.dst)
	}
	u.prog.SetPath(u.dst)
}

func (u *ytdlpUpdater) run(ctx context.Context) {
	for {
		u.once(ctx)
		select {
		case <-ctx.Done():
			return
		case <-time.After(u.interval):
		}
	}
}

func lastLine(s string) string {
	s = strings.TrimSpace(s)
	if i := strings.LastIndexByte(s, '\n'); i >= 0 {
		return s[i+1:]
	}
	return s
}
