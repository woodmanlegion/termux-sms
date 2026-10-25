# _termux_sms_lib.sh — shared config/state/message-log functions for termux-sms.
#
# This is the actual "message-manager" module: one place that knows how to
# parse the shared config, how to record a message (either direction) and
# how to load/save poll state. termux-sms-poll uses it for inbound; the
# send entrypoints use it for outbound.
#
# Sourced, never executed. POSIX sh (no bash-isms), jq for all JSON.
# The caller sets BIN_DIR to the directory holding the package bins before
# sourcing, and may set TSMS_LOG_TAG for the stderr prefix.
#
# Ported from _termux_sms_lib.py on 2026-10-25: python3 is not part of a
# base Termux install and is not something this package should drag in.
# No openclaw dependency, same as the rest of this package.

TSMS_CONFIG_DIR="$HOME/.config/termux-sms"    # user-edited: config, handlers.d
TSMS_DATA_DIR="$HOME/.termux-sms"             # package-generated: state, messages, media

TSMS_CONFIG_FILE="$TSMS_CONFIG_DIR/config"
TSMS_HANDLERS_DIR="$TSMS_CONFIG_DIR/handlers.d"
TSMS_STATE_FILE="$TSMS_DATA_DIR/state.json"
TSMS_MESSAGES_FILE="$TSMS_DATA_DIR/messages.jsonl"

# The Termux bin dir: Termux:API commands (termux-sms-list, termux-sms-send),
# curl, ffmpeg.
# Overridable only so the package can be exercised off-device with stubs.
TERMUX_BIN_DIR="${TERMUX_BIN_DIR:-/data/data/com.termux/files/usr/bin}"

TSMS_LOG_TAG="${TSMS_LOG_TAG:-termux-sms}"

tsms_warn() { printf '[%s] WARN: %s\n' "$TSMS_LOG_TAG" "$*" >&2; }
tsms_err()  { printf '[%s] ERROR: %s\n' "$TSMS_LOG_TAG" "$*" >&2; }

# ISO-8601 UTC with microseconds, same shape datetime.isoformat() produced.
tsms_now() { date -u +%Y-%m-%dT%H:%M:%S.%6N+00:00; }

tsms_expand_tilde() {
    case $1 in
        "~")   printf '%s' "$HOME" ;;
        "~/"*) printf '%s%s' "$HOME" "${1#\~}" ;;
        *)     printf '%s' "$1" ;;
    esac
}

# ── Config ──────────────────────────────────────────────────────────────────
# One INI-style file: KEY = value, # comments (full-line and inline), keys
# case-insensitive, last occurrence wins.

# tsms_cfg_file_get KEY  -> prints the value; exit 1 if the key is absent.
tsms_cfg_file_get() {
    [ -f "$TSMS_CONFIG_FILE" ] || return 1
    awk -v want="$1" '
        { line = $0; gsub(/^[ \t]+|[ \t]+$/, "", line) }
        line == "" || line ~ /^#/ { next }
        index(line, "=") == 0   { next }
        {
            k = substr(line, 1, index(line, "=") - 1)
            v = substr(line, index(line, "=") + 1)
            sub(/#.*/, "", v)
            gsub(/^[ \t]+|[ \t]+$/, "", k); gsub(/^[ \t]+|[ \t]+$/, "", v)
            if (tolower(k) == want) { val = v; found = 1 }
        }
        END { if (found) print val; exit found ? 0 : 1 }
    ' "$TSMS_CONFIG_FILE"
}

# tsms_cfg_resolve KEY "ENV1 ENV2 ..." DEFAULT
# Priority: config file, then the listed env vars in order, then DEFAULT.
# Sets CFG_<KEY> and SRC_<KEY> (file:<path> | env:<NAME> | default).
tsms_cfg_resolve() {
    _k=$1; _envs=$2; _def=$3; _src=""
    if _v=$(tsms_cfg_file_get "$_k"); then
        _src="file:$TSMS_CONFIG_FILE"
    else
        for _e in $_envs; do
            eval "_ev=\${$_e:-}"
            if [ -n "$_ev" ]; then _v=$_ev; _src="env:$_e"; break; fi
        done
        if [ -z "$_src" ]; then _v=$_def; _src=default; fi
    fi
    eval "CFG_$_k=\$_v; SRC_$_k=\$_src"
}

# ── State (poll high-water marks) ────────────────────────────────────────────

# Prints the state JSON; exit 1 if there is no (valid) state file yet. The
# caller must then use tsms_init_fresh_state rather than assume {-1, 0}: a
# fresh install defaulting to "the beginning of time" replayed years of real
# device history and, for MMS, never finished in time to even save state.
tsms_load_state() {
    [ -f "$TSMS_STATE_FILE" ] || return 1
    jq -ce . "$TSMS_STATE_FILE" 2>/dev/null
}

tsms_save_state() {
    mkdir -p "$TSMS_DATA_DIR"
    printf '%s\n' "$1" > "$TSMS_STATE_FILE"
}

# tsms_run_json TIMEOUT cmd args...  -> JSON array on stdout, always.
# Anything that is not a JSON document (crash, timeout, garbage) becomes []
# with a warning, so one bad fetch never aborts a poll pass.
tsms_run_json() {
    _t=$1; shift
    _out=$(timeout "$_t" "$@" 2>/dev/null); _rc=$?
    if printf '%s' "$_out" | jq -e . >/dev/null 2>&1; then
        printf '%s' "$_out"
    else
        tsms_warn "$(basename "$1") failed (exit $_rc, no JSON)"
        printf '[]'
    fi
}

tsms_init_fresh_state() {
    _sms=$(tsms_run_json 45 "$BIN_DIR/sms-receive" --limit 1 --json)
    _mms=$(tsms_run_json 45 "$BIN_DIR/mms-receive" --limit 1 --no-save --json)
    jq -cn --argjson s "$_sms" --argjson m "$_mms" \
        '{smsHighWater: (([$s[].id] | max) // -1), mmsHighWater: (([$m[].id] | max) // 0)}'
}

# ── The message manager itself: one log, both directions ───────────────────

# tsms_log_message DIRECTION KIND RECORD_JSON
# DIRECTION: inbound|outbound. KIND: sms|mms. RECORD_JSON: whatever fields
# are relevant -- this just stamps direction/kind/time and appends.
tsms_log_message() {
    mkdir -p "$TSMS_DATA_DIR"
    jq -cn --arg d "$1" --arg k "$2" --arg t "$(tsms_now)" --argjson r "$3" \
        '{direction: $d, kind: $k, loggedAt: $t} + $r' >> "$TSMS_MESSAGES_FILE"
}

# tsms_capture_json TIMEOUT cmd args...  -> the command's JSON payload.
# Empty output -> {}; timeout or non-JSON -> {"status":"error","error":...}.
tsms_capture_json() {
    _t=$1; shift
    _out=$(timeout "$_t" "$@" 2>/dev/null); _rc=$?
    if [ "$_rc" -eq 124 ]; then
        jq -cn --arg e "$(basename "$1") timed out after ${_t}s" '{status: "error", error: $e}'
    elif [ -z "$(printf '%s' "$_out" | tr -d '[:space:]')" ]; then
        printf '{}'
    elif printf '%s' "$_out" | jq -e . >/dev/null 2>&1; then
        printf '%s' "$_out"
    else
        jq -cn --arg e "invalid JSON from $(basename "$1")" '{status: "error", error: $e}'
    fi
}

# tsms_send_sms TO BODY [TAG]  -> prints sms-send's payload; exit 0 iff sent.
# Logs the outbound attempt, success or failure, before returning. TAG is an
# optional free-form label (e.g. "slash") stored only when present.
tsms_send_sms() {
    _to=$1; _body=$2; _tag=${3:-}
    _payload=$(tsms_capture_json 35 "$BIN_DIR/sms-send" "$_to" "$_body" --json)
    _rec=$(jq -cn --arg to "$_to" --arg body "$_body" --arg tag "$_tag" --argjson p "$_payload" '
        {to: $to, body: $body,
         status: (if $p.status == "sent" then "sent" else "error" end),
         error: $p.error}
        + (if $tag != "" then {tag: $tag} else {} end)')
    tsms_log_message outbound sms "$_rec"
    printf '%s\n' "$_payload"
    [ "$(printf '%s' "$_payload" | jq -r '.status')" = sent ]
}

# tsms_send_mms TO FILE [TAG]  -> same contract as tsms_send_sms, via mms-send.
tsms_send_mms() {
    _to=$1; _file=$2; _tag=${3:-}
    _payload=$(tsms_capture_json 120 "$BIN_DIR/mms-send" "$_to" "$_file" --json)
    _rec=$(jq -cn --arg to "$_to" --arg file "$_file" --arg tag "$_tag" --argjson p "$_payload" '
        {to: $to, file: $file,
         status: (if $p.status == "sent" then "sent" else "error" end),
         error: $p.error}
        + (if $tag != "" then {tag: $tag} else {} end)')
    tsms_log_message outbound mms "$_rec"
    printf '%s\n' "$_payload"
    [ "$(printf '%s' "$_payload" | jq -r '.status')" = sent ]
}
