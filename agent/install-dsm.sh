#!/bin/sh
# Install or update an Agent on DSM 7 using an existing YAML configuration.
set -eu
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || fail "Run as root."
[ -f /etc.defaults/synoinfo.conf ] || fail "Synology DSM is required."
command -v systemctl >/dev/null || fail "systemd is required."
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || fail "Usage: $0 /volumeN [config.yml]"
volume=$1
case "$volume" in /volume[1-9]*) ;; *) fail "Specify a DSM data volume." ;; esac
case "${volume#/volume}" in *[!0-9]*) fail "Invalid volume." ;; esac
[ -d "$volume" ] && grep -q " $volume " /proc/mounts || fail "Data volume is not mounted."
base="$volume/@nezha-agent"
unit=/etc/systemd/system/nezha-agent.service
[ ! -L "$base" ] || fail "Installation directory must not be a symlink."
mkdir -p "$base"
chmod 700 "$base"
config="$base/config.yml"
[ ! -L "$config" ] || fail "Configuration must not be a symlink."
if [ ! -s "$config" ]; then
    [ "$#" = 2 ] && [ -s "$2" ] || fail "Provide an existing Agent configuration (including UUID)."
    cp "$2" "$config"
fi
chmod 600 "$config"
case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    armv7l) arch=arm ;;
    *) fail "Unsupported architecture." ;;
esac
tmp=$(mktemp -d "$base/.install.XXXXXX")
trap 'rm -rf "$tmp"' 0
trap 'exit 1' HUP INT TERM
curl -fsSL --retry 2 --max-time 120 "https://github.com/nezhahq/agent/releases/latest/download/nezha-agent_linux_$arch.zip" -o "$tmp/agent.zip"
if command -v unzip >/dev/null; then
    unzip -q "$tmp/agent.zip" -d "$tmp"
elif command -v 7z >/dev/null; then
    7z x -y "$tmp/agent.zip" "-o$tmp" >/dev/null
else
    fail "unzip or 7z is required."
fi
chmod 700 "$tmp/nezha-agent"
"$tmp/nezha-agent" --version
cat > "$tmp/nezha-agent.service" <<UNIT
[Unit]
Description=Nezha Agent
After=network-online.target
Wants=network-online.target
RequiresMountsFor=$base

[Service]
Type=simple
User=root
WorkingDirectory=$base
ExecStart=$base/nezha-agent -c $config
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
UNIT
# Preserve the previous executable and service definition for rollback.
[ ! -f "$base/nezha-agent" ] || cp -p "$base/nezha-agent" "$base/nezha-agent.previous"
[ ! -f "$unit" ] || cp -p "$unit" "$base/nezha-agent.service.previous"
mv "$tmp/nezha-agent" "$base/nezha-agent"
cp "$tmp/nezha-agent.service" "$base/nezha-agent.service"
cp "$base/nezha-agent.service" "$unit"
systemctl daemon-reload
systemctl enable nezha-agent.service
if systemctl restart nezha-agent.service && sleep 3 && systemctl is-active --quiet nezha-agent.service; then
    :
else
    if [ -f "$base/nezha-agent.previous" ] && [ -f "$base/nezha-agent.service.previous" ]; then
        cp -p "$base/nezha-agent.previous" "$base/nezha-agent"
        cp -p "$base/nezha-agent.service.previous" "$unit"
        cp -p "$unit" "$base/nezha-agent.service"
        systemctl daemon-reload
        systemctl restart nezha-agent.service || true
    fi
    fail "Agent failed to start; inspect journalctl."
fi
printf '%s\n' "Agent running. Verify the existing node in Dashboard."
