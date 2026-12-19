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
[ -d "$volume" ] || fail "Data volume does not exist."
awk -v volume="$volume" '$2 == volume { mounted=1 } END { exit !mounted }' /proc/mounts || fail "Data volume is not mounted."
base="$volume/@nezha-agent"
service=nezha-agent.service
unit=/etc/systemd/system/nezha-agent.service
agent="$base/nezha-agent"
config="$base/config.yml"
backup="$base/$service"
[ ! -L "$base" ] || fail "Installation directory must not be a symlink."

# An absent UUID makes the Agent generate a new node. Accept the simple top-level
# scalar emitted by the Agent, not a nested key, a comment or a duplicate.
check_identity() {
    awk '
    /^(uuid|"uuid"|\047uuid\047)[[:blank:]]*:/ {
        count++
        if (!/^[^:]*:[[:blank:]]+/) next
        sub(/^[^:]*:[[:blank:]]*/, "")
        sub(/[[:space:]]+#.*$/, "")
        sub(/[[:space:]]+$/, "")
        if (/^".*"$/ || /^\047.*\047$/) $0 = substr($0, 2, length($0)-2)
        if (length($0) == 36 && split($0, parts, "-") == 5 &&
            length(parts[1]) == 8 && length(parts[2]) == 4 && length(parts[3]) == 4 &&
            length(parts[4]) == 4 && length(parts[5]) == 12 && !/[^[:xdigit:]-]/) valid=1
    }
    END { exit !(count == 1 && valid) }
    ' < "$1" || fail "Expected one top-level uuid field containing a dashed UUID."
}

case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    armv7l) arch=arm ;;
    *) fail "Unsupported architecture." ;;
esac
# All volumes share the same service. Serialize installers before taking snapshots.
lock=/run/nezha-agent-install.lock
mkdir "$lock" || fail "Cannot acquire $lock. Check for another installer."
staging=
unit_stage=
rollback_needed=no
restore_file() {
    if [ -f "$1" ]; then
        mv -f "$1" "$2"
    else
        rm -f "$2"
    fi
}
finish() {
    status=$?
    trap - 0
    trap '' HUP INT TERM
    set +e
    if [ "$rollback_needed" = yes ]; then
        # A migration may have an old /opt unit but no binary on this volume.
        # Restore each path independently, including the absence of a file.
        printf '%s\n' 'Installation failed; restoring the previous service.' >&2
        failed=no
        if ! systemctl stop "$service" && systemctl is-active --quiet "$service"; then failed=yes; fi
        if [ "$enable_attempted" = yes ] && [ "$was_enabled" = no ]; then
            systemctl disable "$service" || failed=yes
        fi
        restore_file "$staging/old-agent" "$agent" || failed=yes
        restore_file "$staging/old-backup" "$backup" || failed=yes
        restore_file "$staging/old-config" "$config" || failed=yes
        restore_file "$unit_stage/old-unit" "$unit" || failed=yes
        systemctl daemon-reload || failed=yes
        if [ "$was_active" = yes ]; then
            systemctl restart "$service" || failed=yes
        fi
        if [ "$failed" = yes ]; then
            printf 'Rollback incomplete. Inspect journalctl and retained files in %s and %s.\n' "$staging" "$unit_stage" >&2
            rmdir "$lock"
            exit 1
        fi
    fi
    if [ -n "$unit_stage" ]; then rm -rf "$unit_stage"; fi
    if [ -n "$staging" ]; then rm -rf "$staging"; fi
    rmdir "$lock"
    exit "$status"
}
trap finish 0
trap 'exit 1' HUP INT TERM
for path in "$config" "$agent" "$unit" "$backup"; do
    if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
        fail "Expected a regular file: $path"
    fi
done
mkdir -p "$base"
chmod 700 "$base"
staging=$(mktemp -d "$base/.install.XXXXXX")
if [ -f "$config" ]; then
    check_identity "$config"
else
    [ "$#" = 2 ] && [ -f "$2" ] || fail "Provide an existing Agent configuration (including UUID)."
    # A migration source can change during download. Install only the validated copy.
    cp -- "$2" "$staging/new-config"
    chmod 600 "$staging/new-config"
    check_identity "$staging/new-config"
fi
curl -fsSL --retry 2 --max-time 120 "https://github.com/nezhahq/agent/releases/latest/download/nezha-agent_linux_$arch.zip" -o "$staging/agent.zip"
if command -v unzip >/dev/null; then
    unzip -q "$staging/agent.zip" -d "$staging"
elif command -v 7z >/dev/null; then
    7z x -y "$staging/agent.zip" "-o$staging" >/dev/null
else
    fail "unzip or 7z is required."
fi
chmod 700 "$staging/nezha-agent"
"$staging/nezha-agent" --version
# Stage the system unit on its own filesystem so every replacement is a rename.
unit_stage=$(mktemp -d "${unit%/*}/.nezha-install.XXXXXX")
cat > "$unit_stage/new-unit" <<UNIT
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
chmod 644 "$unit_stage/new-unit"
cp "$unit_stage/new-unit" "$staging/new-backup"
if [ -f "$agent" ]; then cp -p "$agent" "$staging/old-agent"; fi
if [ -f "$backup" ]; then cp -p "$backup" "$staging/old-backup"; fi
if [ -f "$unit" ]; then cp -p "$unit" "$unit_stage/old-unit"; fi
if [ -f "$staging/new-config" ]; then
    [ ! -e "$config" ] || fail "A configuration appeared during installation. Retry."
else
    check_identity "$config"
    cp -p "$config" "$staging/old-config"
fi
was_active=no
was_enabled=no
enable_attempted=no
if systemctl is-active --quiet "$service"; then was_active=yes; fi
if systemctl is-enabled --quiet "$service"; then was_enabled=yes; fi

# Arm the exit trap before the first mutation: set -e also exits on reload/enable failures.
rollback_needed=yes
if [ -f "$staging/new-config" ]; then
    mv -f "$staging/new-config" "$config"
else
    chmod 600 "$config"
fi
mv -f "$staging/nezha-agent" "$agent"
mv -f "$staging/new-backup" "$backup"
mv -f "$unit_stage/new-unit" "$unit"
systemctl daemon-reload
if [ "$was_enabled" = no ]; then
    enable_attempted=yes
    systemctl enable "$service"
fi
systemctl restart "$service"
sleep 3
systemctl is-active --quiet "$service" || fail "Agent failed to start; inspect journalctl."
rollback_needed=no
printf '%s\n' "Agent running. Verify the existing node in Dashboard."
