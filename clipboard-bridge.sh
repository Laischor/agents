#!/usr/bin/env bash
# Mirror macOS clipboard image + text into data/clipboard for the agents container.
# Claude Code / Cursor CLI / Pi inside Docker read them via the xclip/wl-paste stubs.
# Usage: ./clipboard-bridge.sh           # foreground
#        ./clipboard-bridge.sh --daemon  # background (PID in data/clipboard/bridge.pid)

set -euo pipefail

AGENTS_DIR="$(cd "$(dirname "$0")" && pwd)"
CLIP_DIR="${AGENTS_CLIPBOARD_DIR:-$AGENTS_DIR/data/clipboard}"
IMG="$CLIP_DIR/image.png"
TMP="$CLIP_DIR/image.png.tmp"
TEXT="$CLIP_DIR/text.txt"
TEXT_TMP="$CLIP_DIR/text.txt.tmp"
TEXT_IN="$CLIP_DIR/text.out"
TEXT_WORK="$CLIP_DIR/text.out.processing"
PIDFILE="$CLIP_DIR/bridge.pid"
LOGFILE="$CLIP_DIR/bridge.log"
INTERVAL="${AGENTS_CLIPBOARD_INTERVAL:-0.4}"

log() { printf '%s\n' "$*" >&2; }

require_macos() {
  [[ "$(uname -s)" == "Darwin" ]] || {
    log "error: clipboard-bridge requires macOS (host clipboard)"
    exit 1
  }
}

write_png_from_clipboard() {
  # Write clipboard PNG to $1. Exit 0 on success, 1 if clipboard has no PNG.
  local out="$1"
  osascript >/dev/null 2>&1 <<APPLESCRIPT
try
  set png_data to (the clipboard as «class PNGf»)
on error
  error "no-png"
end try
set fRef to open for access (POSIX file "$out") with write permission
try
  set eof fRef to 0
  write png_data to fRef
end try
close access fRef
APPLESCRIPT
}

sync_image_from_host() {
  if write_png_from_clipboard "$TMP"; then
    mv -f "$TMP" "$IMG"
  else
    rm -f "$TMP" "$IMG"
  fi
}

sync_text_from_container() {
  [[ -f "$TEXT_IN" ]] || return 0
  # Rename first so a concurrent container copy creates a fresh text.out.
  mv -f "$TEXT_IN" "$TEXT_WORK" 2>/dev/null || return 0
  pbcopy <"$TEXT_WORK" 2>/dev/null || true
  rm -f "$TEXT_WORK"
}

sync_text_from_host() {
  # pbpaste is empty when the clipboard holds no text (e.g. image-only).
  if pbpaste >"$TEXT_TMP" 2>/dev/null; then
    if [[ -s "$TEXT_TMP" ]]; then
      cmp -s "$TEXT_TMP" "$TEXT" || mv -f "$TEXT_TMP" "$TEXT"
      rm -f "$TEXT_TMP"
    else
      rm -f "$TEXT_TMP"
    fi
  else
    rm -f "$TEXT_TMP"
  fi
}

sync_once() {
  sync_text_from_container
  sync_image_from_host
  sync_text_from_host
}

run_loop() {
  mkdir -p "$CLIP_DIR"
  # shellcheck disable=SC2064
  trap 'rm -f "$TMP" "$TEXT_TMP"; [[ -f "$PIDFILE" ]] && [[ "$(cat "$PIDFILE" 2>/dev/null)" == "$$" ]] && rm -f "$PIDFILE"' EXIT
  echo $$ >"$PIDFILE"
  log "clipboard-bridge watching macOS clipboard → $IMG + $TEXT (interval ${INTERVAL}s)"
  while true; do
    sync_once || true
    sleep "$INTERVAL"
  done
}

is_running() {
  local pid
  [[ -f "$PIDFILE" ]] || return 1
  pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  [[ -n "${pid:-}" ]] || return 1
  kill -0 "$pid" 2>/dev/null
}

cmd="${1:-}"
require_macos
mkdir -p "$CLIP_DIR"

case "$cmd" in
  --daemon|daemon)
    if is_running; then
      log "clipboard-bridge already running (pid $(cat "$PIDFILE"))"
      exit 0
    fi
    nohup "$0" >>"$LOGFILE" 2>&1 &
    # child writes pidfile; give it a moment
    sleep 0.2
    if is_running; then
      log "clipboard-bridge started (pid $(cat "$PIDFILE"))"
      exit 0
    fi
    log "error: clipboard-bridge failed to start — see $LOGFILE"
    exit 1
    ;;
  --stop|stop)
    if ! is_running; then
      rm -f "$PIDFILE"
      log "clipboard-bridge not running"
      exit 0
    fi
    kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE"
    log "clipboard-bridge stopped"
    exit 0
    ;;
  --status|status)
    if is_running; then
      printf 'running pid=%s image=%s\n' "$(cat "$PIDFILE")" "$([[ -s $IMG ]] && echo yes || echo no)"
      exit 0
    fi
    printf 'stopped\n'
    exit 1
    ;;
  ""|--foreground|foreground)
    if is_running && [[ "$(cat "$PIDFILE")" != "$$" ]]; then
      log "error: already running (pid $(cat "$PIDFILE")); use --stop first"
      exit 1
    fi
    run_loop
    ;;
  -h|--help)
    cat <<EOF
Usage: $(basename "$0") [--daemon|--stop|--status|--foreground]

Mirrors macOS clipboard PNGs into:
  $IMG
and plain text into:
  $TEXT

Copies made inside the container (text.out) are pushed to the macOS clipboard.
The agents container exposes this via xclip/wl-paste/wl-copy stubs so Claude
Code, Cursor CLI and Pi can copy/paste text and Ctrl+V screenshots.
EOF
    exit 0
    ;;
  *)
    log "unknown option: $cmd (try --help)"
    exit 1
    ;;
esac
