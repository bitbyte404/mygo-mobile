# MyGo 音乐 on the web

The same Flutter app, compiled to JavaScript (`flutter build web`), served together with a small Go
server, **the relay** (`relay/`). One container, one origin.

## Architecture

```
browser ──────────────── https://music.example ───────────────── mygo-relay (Go, :8080)
  Flutter app (main.dart.js, CanvasKit)          GET /…              static build/web (SPA, gzip, COOP/COEP)
  plugin: module Worker web/mygo/plugin_worker.js  POST /relay         plugin fetch → allowed hosts only
    host API in JS (storage, settings, crypto)     GET  /stream        audio, Range passed through (206)
    storage: IndexedDB "mygo" (same layout as      GET  /img           cover art (image/* only)
    the phone: plugins/<id>/, plugin-data/<id>/)   /api/github/*       GitHub zip/manifest downloads
  audio: <audio> via just_audio → /stream          /api/plugins        registry = the allowlist
  fonts: web/fonts/NotoSansSC-*.woff2 (bundled)    /api/session        token → HttpOnly cookie
                                                   /gfonts/*           cached Flutter fallback fonts
```

- **Plugins run in the browser**, not on the server: each plugin is a module Worker with the
  desktop host API re-implemented in JS. Their `fetch` goes to `/relay` in an envelope (so the
  plugin's own Cookie/User-Agent/Referer headers survive), and the answer comes back with status,
  headers (Set-Cookie too) and bytes. Sockets, XHR, EventSource and importScripts are removed
  from the worker.
- **Plugin data stays in the browser** (IndexedDB). The relay keeps no sign-ins, cookies or
  plugin storage; its data dir only holds `plugins.json` (which plugins are registered and the
  hosts each declared).
- **Audio** plays from `/stream?plugin=<id>&url=…&h=…`: the relay passes Range through, so the
  browser gets `206` and seeks; FLAC (lossless) plays natively in Chromium/Firefox/Safari.
- **Fonts**: the CJK font (Noto Sans SC Regular + Bold, woff2) and Roboto are bundled; CanvasKit
  is bundled (`--no-web-resources-cdn`). Nothing is loaded from Google or a CDN. Rare glyphs
  (emoji, other scripts) use Flutter's fallback fonts through `/gfonts/` (the relay fetches them
  from fonts.gstatic.com once and caches them; if that is unreachable those glyphs are just missing).

## Security model

- **RELAY_TOKEN** (set it on anything reachable by others). Every API, relay, stream and image
  request needs it; the app asks once and trades it for an HttpOnly, SameSite=Strict cookie that
  holds an HMAC of the token, not the token (changing the token signs everyone out). Wrong tokens
  are slowed down. `Authorization: Bearer <token>` works too (scripts).
- **Allowlist**: `/relay` only reaches the hosts the registered plugins declare in
  `permissions.network`. A GitHub plugin is registered by the relay downloading the repository
  itself, so a client cannot claim hosts the manifest does not list. `RELAY_REPOS` limits which
  repositories may register at all. `/stream` also accepts the declared hosts' registrable domains
  (audio CDNs) plus `RELAY_MEDIA_HOSTS`, and only answers audio. `/img` answers images only; behind
  a token it may reach any public host (cover CDNs are never in manifests), without a token only
  the plugin domains.
- **No private network**: targets (and every redirect hop) must resolve to public addresses
  (loopback, RFC 1918, link-local, CGNAT, ULA… are refused) unless `RELAY_ALLOW_PRIVATE=1` (tests).
- The browser's own cookies never go upstream. The page is cross-origin isolated (COOP/COEP/CORP).
- **Device tokens** (`POST /api/pair`, signed in): the web app's "Pair the phone app" asks the
  relay for one and shows it as a QR code / `mygo-music://relay?url=…&token=…` link. It is
  `mgd1.<nonce>.<HMAC of the nonce under RELAY_TOKEN>`: the relay stores nothing, RELAY_TOKEN never
  leaves it, and changing RELAY_TOKEN revokes every device token.
- **Programs for plugins** (`/api/exec`, relay/exec.go; MyGo Music's `host.spawn`): only with a
  `RELAY_TOKEN`; only programs the registered plugin declares in `permissions.process` (MyGo
  Music's matching rule) *and* that are on `RELAY_EXEC` and found on the relay; arguments as argv,
  never a shell; a working folder per plugin under `/data/exec` and an environment with no relay
  secrets; `RELAY_EXEC_TIMEOUT` per program, `RELAY_EXEC_MAX_OUTPUT` of stdout (and of stderr),
  `RELAY_EXEC_MAX_PROCS` at once (8 per plugin); closing the event stream kills the program and
  whatever it started. A program runs with the plugin's arguments, and some programs can run others
  (yt-dlp's `--exec`, for one), so allowing a plugin to start programs trusts it with the container,
  as the desktop trusts it with the computer. While a plugin has a program running, its fetches and
  streams may reach the relay's loopback (where ffmpeg `-listen` serves), never the relay's own port.
- The container runs as uid 65532 (`nonroot`), read-only except `/data` (and a `/tmp` tmpfs).
  The image is Debian slim (yt-dlp's build needs glibc and zlib) with static ffmpeg/ffprobe,
  yt-dlp and Deno (which yt-dlp uses for YouTube); yt-dlp is copied to `/data/bin` and updated
  there (`yt-dlp -U`, checksummed) at start and daily.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `RELAY_TOKEN` | (none) | Access token. Unset = open (a warning is logged). |
| `LISTEN` | `:8080` | Listen address. |
| `RELAY_STATIC` | `web` (`/app/web` in the image) | The Flutter web build. |
| `RELAY_DATA` | `data` (`/data` in the image) | Where `plugins.json`, the updated yt-dlp (`bin/`) and programs' working folders (`exec/`) are kept. |
| `RELAY_REPOS` | (any) | Comma list of `owner/repo` allowed to register. |
| `RELAY_MEDIA_HOSTS` | | Extra hosts for `/stream` and `/img` (`*.example.com` patterns). |
| `RELAY_ALLOW_MANIFEST_UPLOAD` | off | Let zip-installed plugins register without a token. |
| `RELAY_SECURE_COOKIE` | off | Mark the session cookie Secure (set it behind https). |
| `RELAY_ALLOW_PRIVATE` | off | Allow private addresses (tests only). |
| `HTTPS_PROXY` / `HTTP_PROXY` / `NO_PROXY` | | Outbound proxy for the relay's requests (and its programs'). |
| `RELAY_EXEC` | `yt-dlp,ffmpeg,ffprobe` | Programs plugins may start, looked up on `PATH` (with `/data/bin` first); `off` for none. Needs `RELAY_TOKEN`. |
| `RELAY_EXEC_TIMEOUT` | `1h` | Longest a program may run. |
| `RELAY_EXEC_MAX_OUTPUT` | `67108864` | Most bytes of stdout (and of stderr) a program may write. |
| `RELAY_EXEC_MAX_PROCS` | `16` | Programs running at once (8 per plugin). |
| `RELAY_YTDLP_UPDATE` | on | Keep yt-dlp up to date in `/data/bin`; `0` to use the image's as it is. |

## Build and run

```bash
# full build in Docker (Flutter + Go), multi-arch capable
docker build -t mygo-web .

# or build here, ship files (fast on a small server)
flutter build web --release --no-web-resources-cdn && sh tool/stamp_sw.sh
(cd relay && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o ../dist/mygo-relay .)
docker build -f Dockerfile.prebuilt -t mygo-web .

# without Docker
RELAY_TOKEN=… RELAY_STATIC=build/web RELAY_DATA=./data ./dist/mygo-relay
```

## Deploy (docker compose)

```bash
echo "RELAY_TOKEN=$(openssl rand -hex 24)" > .env
mkdir -p data && sudo chown 65532:65532 data
docker compose up -d --build          # MYGO_DOCKERFILE=Dockerfile.prebuilt for prebuilt files
```

It listens on `127.0.0.1:18090` only; put a TLS reverse proxy in front, e.g. Caddy:

```
music.example.com {
    reverse_proxy 127.0.0.1:18090
}
```

Serving under a sub-path works (`flutter build web --base-href /music/` and proxy `/music/*` with
the prefix stripped). Health: `GET /healthz`; the image's HEALTHCHECK runs `mygo-relay -healthcheck`.

Install a plugin by opening `https://music.example.com/?install=owner/repo`, or from the plugins page.

## Home-screen app (PWA)

- **Manifest** (`web/manifest.json`): `id` and `start_url` are `/`, `scope` `/`, `display`
  standalone, the icons plus `apple-touch-icon.png` (180×180, also `-precomposed`) for iOS. The relay
  serves it as `application/manifest+json`. Caveat: `start_url` `/` assumes the app is served at the
  site root; under a sub-path (`--base-href /music/`) change `id`, `start_url` and `scope` to match.
- **iPhone**: iOS copies the manifest and icon when the app is added to the home screen and never
  re-reads them. After a change to the manifest, the icons or the `apple-mobile-web-app-*` tags,
  **remove the home-screen app and add it again** (Share → Add to Home Screen); a reload is not
  enough. The status bar style is `default` (iOS reads it once at launch; `black-translucent`
  draws white text over the page, unreadable in the light theme), so the page starts below the
  status bar on a background from the `theme-color` pair. The viewport tag and the layout glue in
  `index.html` keep the app exactly the visible viewport (safe-area insets measured from
  `env(safe-area-inset-*)`, keyboard, no zoom on a focused field).
- **Service worker** (`web/sw.js`): keeps the app shell (index, `main.dart.js`, CanvasKit, fonts,
  icons, the plugin host in `mygo/`) so the app opens at once. The page itself (navigations,
  `index.html`, `flutter_bootstrap.js`, `version.json`, `manifest.json`) is network first with the
  cache as fallback; the rest of the shell is cache first. The relay is never cached (`/api`,
  `/relay`, `/stream`, `/img`, `/gfonts`, `/healthz`). The relay serves `sw.js` with
  `Cache-Control: no-cache` and `Service-Worker-Allowed: /`, and the page registers it with
  `updateViaCache: 'none'` and checks for an update whenever the app comes back to the foreground.
- **Stamping**: after `flutter build web`, run `sh tool/stamp_sw.sh` (it replaces `__MYGO_BUILD__`
  in `build/web/sw.js` with a hash of the build). Every build is then a new worker with its own
  cache, and the old cache is deleted when it takes over. An unstamped `sw.js` would never update.
- **Updates**: a new worker waits; the page shows "有新版本 · 刷新" and only swaps when it is tapped,
  so code never changes under a running app. The first install offers nothing.
- **Back on iPhone**: on iOS the app keeps out of the browser's history (`setUrlStrategy(null)`).
  Flutter's single history entry behind the app made Safari's edge swipe show the launch screen's
  snapshot (or reload the app) instead of the previous page; with no entry the swipe is the app's
  own Cupertino back gesture. Android browsers keep history, so their back button still steps
  back, and a web app never pops its last page (that would leave the document and reload it).
- **`POST /api/log`** (behind the token): the app reports failures it can't show anywhere useful
  (an install that timed out or failed, with the step it was on) as `{"kind","message","context"}`;
  the relay writes one sanitized line to its log (`docker logs mygo-web`) with the User-Agent, and
  stores nothing. Body limit 8 KB.

## Testing

`relay/`: `go test ./...`. End to end (what was verified): relay with a temp `RELAY_DATA`, headless
Chromium — token gate, install kugou-lite from GitHub, signed-in storage seeded into IndexedDB,
home sections, search 周杰伦 晴天, 我喜欢, play 晴天 lossless (`/stream` 206 `audio/flac`, first bytes
`fLaC`, `currentTime` advancing), lyrics. Screenshots: `screenshots/web.jpg`.
