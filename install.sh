#!/data/data/com.termux/files/usr/bin/bash
# install.sh — installs termux-sms as a standalone package.
#
# Standalone means: no openclaw dependency at all. Any CLI (openclaw's
# termux-sms-channel plugin, pi-agent, a plain cron job, you by hand) can
# use these bins and the one shared poller. Multiple consumers subscribe
# via ~/.config/termux-sms/handlers.d/ instead of each polling the SIM
# independently -- see bin/termux-sms-poll's own docstring for why that
# matters.
#
# What this does:
#   1. Symlinks bin/* into ~/.local/bin/ (or wherever USER_BIN resolves).
#   2. Writes and enables termux-sms-poll's own sv service (via
#      svbase-health, if present on this device -- falls back to a plain
#      runit service definition otherwise, see below).
#   3. Copies config.example to ~/.config/termux-sms/config.example as the
#      prototype, but does NOT write the config itself: copy it to
#      ~/.config/termux-sms/config and fill in your real number.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
HOME="${HOME:-/data/data/com.termux/files/home}"
export SVDIR="${SVDIR:-$PREFIX/var/service}"

CONFIG_DIR="$HOME/.config/termux-sms"   # user-edited: config, handlers.d
DATA_DIR="$HOME/.termux-sms"            # package-generated: state, messages, media
mkdir -p "$CONFIG_DIR/handlers.d" "$DATA_DIR"
# The prototype config lives next to the real one so the operator edits on
# the device from a current example, not from memory. Refreshed on every
# install; the real config is never written or touched here.
cp "$SCRIPT_DIR/config.example" "$CONFIG_DIR/config.example"

# 1. Symlink bins.
USER_BIN="$HOME/.local/bin"
mkdir -p "$USER_BIN"
for f in "$SCRIPT_DIR"/bin/*; do
    case "$(basename "$f")" in _*) continue ;; esac   # sourced libraries are not commands
    name="$(basename "$f")"
    chmod +x "$f"
    ln -sf "$f" "$USER_BIN/$name"
    echo "[termux-sms] linked $name -> $USER_BIN/$name"
done
# Drop links left behind by renamed or removed bins (they point into this
# repo but at nothing).
for l in "$USER_BIN"/*; do
    [[ -L "$l" ]] || continue
    t="$(readlink "$l")"
    if [[ "$t" == "$SCRIPT_DIR/bin/"* && ! -e "$t" ]]; then
        rm -f "$l"
        echo "[termux-sms] removed stale link $(basename "$l") -> $t"
    fi
done

if ! echo "$PATH" | tr ':' '\n' | grep -qx "$USER_BIN"; then
    echo "[termux-sms] WARN: $USER_BIN is not on PATH in this shell"
fi

# 2. Write the poller's sv service. Prefer svbase-health's safe-write +
#    registration if it's installed on this device; otherwise fall back
#    to a plain, unprotected write (same risk tclaw's own run scripts had
#    before svbase-health existed -- acceptable degradation, not silent).
SVBASE_LIB=""
if [[ -f "$HOME/.svbase/svbase.sh" ]]; then
    SVBASE_LIB="$HOME/.svbase/svbase.sh"
fi

POLL_INTERVAL_SEC="${TERMUX_SMS_POLL_INTERVAL_SEC:-10}"
# The run script sets its own environment on purpose: a Termux:Boot-started
# runsvdir carries almost none (no TMPDIR, PATH without $PREFIX/bin), and
# on Android /tmp is not writable, so every mktemp in bin/ would fail.
RUN_SCRIPT_CONTENT="#!/data/data/com.termux/files/usr/bin/bash
export HOME=\"$HOME\"
export PREFIX=\"$PREFIX\"
export TMPDIR=\"\${TMPDIR:-$PREFIX/tmp}\"
export PATH=\"$USER_BIN:$PREFIX/bin:$PREFIX/bin/applets:/system/bin\"
exec 2>&1
while true; do
    \"$USER_BIN/termux-sms-poll\" >&2
    sleep $POLL_INTERVAL_SEC
done
"

if [[ -n "$SVBASE_LIB" ]]; then
    # shellcheck disable=SC1090
    source "$SVBASE_LIB"
    svbase_init_log
    echo -n "$RUN_SCRIPT_CONTENT" | svbase_write_run_script "$SVDIR/termux-sms-poll/run"
else
    echo "[termux-sms] WARN: svbase-health not found -- writing run script directly, no overwrite protection"
    mkdir -p "$SVDIR/termux-sms-poll"
    echo -n "$RUN_SCRIPT_CONTENT" > "$SVDIR/termux-sms-poll/run"
    chmod +x "$SVDIR/termux-sms-poll/run"
fi

# Log service, same svlogd convention as termux-services' own directories
# (sshd, ...): output lands in $PREFIX/var/log/sv/termux-sms-poll/current.
# Without this the poller's stderr goes nowhere. Written once, never
# overwritten -- it carries nothing device-specific.
if [[ ! -f "$SVDIR/termux-sms-poll/log/run" ]]; then
    mkdir -p "$SVDIR/termux-sms-poll/log"
    cat > "$SVDIR/termux-sms-poll/log/run" <<'EOF'
#!/data/data/com.termux/files/usr/bin/sh
pwd=${PWD%/*}
service=${pwd##*/}
mkdir -p "${LOGDIR:-/data/data/com.termux/files/usr/var/log}/sv/$service"
exec svlogd -tt "${LOGDIR:-/data/data/com.termux/files/usr/var/log}/sv/$service"
EOF
    chmod +x "$SVDIR/termux-sms-poll/log/run"
    echo "[termux-sms] log service written -> $PREFIX/var/log/sv/termux-sms-poll/current"
fi

for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ -e "$SVDIR/termux-sms-poll/supervise/ok" ]] && break
    sleep 1
done

if command -v sv-enable >/dev/null 2>&1; then
    sv-enable termux-sms-poll
else
    sv up termux-sms-poll
fi

sleep 2
STATUS="$(sv status termux-sms-poll 2>&1 || true)"
echo "[termux-sms] termux-sms-poll: $STATUS"

if [[ -n "$SVBASE_LIB" ]]; then
    # No enabled_if here on purpose -- receiving (sms-receive/mms-receive)
    # doesn't need FROM_NUMBER configured at all, only sending does. The
    # poller is useful with zero config beyond this install.
    svbase_register "termux-sms-poll" "$USER_BIN/termux-sms-poll (looped)" \
        "always" "" "" "termux-sms" "5"
    echo "[termux-sms] registered with svbase-health"
fi

if [[ ! -f "$CONFIG_DIR/config" ]]; then
    echo "[termux-sms] No config yet -- cp $CONFIG_DIR/config.example $CONFIG_DIR/config and set FROM_NUMBER."
    echo "[termux-sms] The poller will keep running but every send will fail until that's set."
fi

echo "[termux-sms] install complete."
