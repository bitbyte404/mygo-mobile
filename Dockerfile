# MyGo 音乐 web: the Flutter web build served by the Go relay.
#   docker build -t mygo-web .
#   docker run -p 8080:8080 -e RELAY_TOKEN=... -v $PWD/data:/data mygo-web
# See docs/WEB.md. For a server that only runs prebuilt files: Dockerfile.prebuilt.

ARG FLUTTER_VERSION=3.47.9
ARG GO_VERSION=1.27
# Programs plugins may start through the relay (relay/exec.go): static ffmpeg
# and ffprobe, yt-dlp (kept up to date by the relay in /data/bin), and Deno,
# which yt-dlp needs for YouTube's challenges. All multi-arch (amd64, arm64).
ARG FFMPEG_IMAGE=mwader/static-ffmpeg:9.1-1
ARG DENO_IMAGE=denoland/deno:bin-2.9.9

# ---- 1. Flutter web build (always on the build machine's arch) ----
# Flutter from its git tag: prebuilt Flutter images lag behind stable releases.
FROM --platform=$BUILDPLATFORM debian:bookworm-slim AS web
ARG FLUTTER_VERSION
RUN apt-get update \
 && apt-get install -y --no-install-recommends git curl unzip xz-utils ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && git clone --depth 1 -b ${FLUTTER_VERSION} https://github.com/flutter/flutter.git /flutter
ENV PATH=/flutter/bin:$PATH
RUN flutter config --no-analytics >/dev/null && flutter precache --web
WORKDIR /src
COPY pubspec.yaml pubspec.lock ./
RUN flutter pub get
COPY . .
RUN flutter build web --release --no-web-resources-cdn \
 && sh tool/stamp_sw.sh build/web \
 && find build/web -type f \( -name '*.js' -o -name '*.json' -o -name '*.html' -o -name '*.wasm' -o -name '*.otf' -o -name '*.ttf' -o -name '*.frag' -o -name '*.bin' \) \
      -size +1k -exec gzip -9 -k {} \;

# ---- 2. Relay: static Go binary, cross-compiled for the target ----
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine AS relay
ARG TARGETOS TARGETARCH
WORKDIR /src
COPY relay/ ./
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags='-s -w' -o /out/mygo-relay . \
 && mkdir -p /out/data

# ---- 3. Programs for plugins ----
FROM ${FFMPEG_IMAGE} AS ffmpeg
FROM ${DENO_IMAGE} AS deno
# yt-dlp's own build for the target (glibc), from its latest release.
FROM --platform=$BUILDPLATFORM alpine:3 AS ytdlp
ARG TARGETARCH
RUN apk add --no-cache curl ca-certificates \
 && case "$TARGETARCH" in amd64) f=yt-dlp_linux ;; arm64) f=yt-dlp_linux_aarch64 ;; *) echo "no yt-dlp build for $TARGETARCH" >&2; exit 1 ;; esac \
 && curl -fsSL -o /yt-dlp "https://github.com/yt-dlp/yt-dlp/releases/latest/download/$f" \
 && chmod 755 /yt-dlp

# ---- 4. Runtime: Debian slim (yt-dlp needs glibc and zlib), non-root ----
FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd -g 65532 nonroot && useradd -u 65532 -g 65532 -d /data -s /usr/sbin/nologin nonroot
COPY --from=ffmpeg /ffmpeg /ffprobe /usr/local/bin/
COPY --from=deno /deno /usr/local/bin/deno
COPY --from=ytdlp /yt-dlp /usr/local/bin/yt-dlp
COPY --from=relay /out/mygo-relay /app/mygo-relay
COPY --from=web /src/build/web /app/web
COPY --from=relay --chown=65532:65532 /out/data /data
ENV LISTEN=:8080 RELAY_STATIC=/app/web RELAY_DATA=/data
EXPOSE 8080
VOLUME ["/data"]
USER 65532:65532
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s CMD ["/app/mygo-relay", "-healthcheck"]
ENTRYPOINT ["/app/mygo-relay"]
