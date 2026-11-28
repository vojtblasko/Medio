#!/bin/zsh
# Run from this checkout. Pass --cloudflared to start a public HTTPS tunnel.
set -eu
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
exec python3 "${0:A:h}/serve_music.py" "$@"
