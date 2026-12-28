#!/usr/bin/env bash
# Offline safety & config regression tests for termux-sms (uses fake su/curl, zero phone access).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAKE_BIN="$TMP/fakebin"
OUT_DIR="$TMP/out"
CFG_DIR="$TMP/cfg"
DATA_DIR="$TMP/data"
mkdir -p "$FAKE_BIN" "$OUT_DIR" "$CFG_DIR" "$DATA_DIR"

# Fake su: answers content query/read and executes any injected shell payload if quoting breaks.
cat > "$FAKE_BIN/su" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-c" ]]; then
  shift
  cmd="$1"
  if [[ "$cmd" == *"content://mms/inbox"* ]]; then
    echo "Row: 0 _id=1, date=1797500000, msg_box=1, thread_id=1"
    exit 0
  elif [[ "$cmd" == *"content://mms/1/addr"* ]]; then
    echo "Row: 0 address=+15550001111, type=137"
    exit 0
  elif [[ "$cmd" == *"content://mms/1/part"* ]]; then
    echo "Row: 0 _id=9, ct=image/jpeg, _data=/data/x/app_parts/PART_1797500000_a';touch $TEST_MARKER_RECV;'.jpg, name=a';touch $TEST_MARKER_NAME;'.jpg, text=NULL"
    exit 0
  elif [[ "$cmd" == *"/system/bin/content read --uri content://mms/part/9"* ]]; then
    printf '\xff\xd8\xff\xe0TESTJPEG'
    exit 0
  else
    sh -c "$cmd"
    exit $?
  fi
fi
exit 1
EOF
chmod +x "$FAKE_BIN/su"

cat > "$FAKE_BIN/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$TMP/curl-args.txt"
printf 'HTTP/1.1 200 OK\r\n\r\n'
EOF
chmod +x "$FAKE_BIN/curl"

export TEST_MARKER_RECV="$TMP/MARKER_RECV"
export TEST_MARKER_NAME="$TMP/MARKER_NAME"
export PATH="$FAKE_BIN:$PATH"
export HOME="$TMP/home"
mkdir -p "$HOME/.config/termux-sms" "$HOME/.termux-sms"

echo "=== 1. mms-receive: quoted _data/name never executes via su, uses MIME ext, writes 0600 ==="
RECV_JSON="$(TERMUX_BIN_DIR="$FAKE_BIN" sh "$ROOT/bin/mms-receive" --limit 1 --save "$OUT_DIR" --json)"
[[ ! -e "$TEST_MARKER_RECV" ]] || { echo "FAIL: MARKER_RECV created!"; exit 1; }
[[ ! -e "$TEST_MARKER_NAME" ]] || { echo "FAIL: MARKER_NAME created!"; exit 1; }
SAVED="$(printf '%s' "$RECV_JSON" | jq -r '.[0].parts[0].saved_path // ""')"
[[ "$SAVED" == "$OUT_DIR"/*/part_9.jpg || "$SAVED" == "$OUT_DIR/part_9.jpg" ]] || { echo "FAIL: unexpected saved path: $SAVED"; exit 1; }
[[ -s "$SAVED" ]] || { echo "FAIL: saved file empty"; exit 1; }
MODE="$(stat -c %a "$SAVED")"
[[ "$MODE" == "600" ]] || { echo "FAIL: expected mode 600, got $MODE"; exit 1; }
echo "PASS: mms-receive safe + 0600 ($SAVED)"

echo "=== 2. mms-http-send: fails when FROM_NUMBER is unset ==="
printf 'MMSC = https://mms.example.test\nPROXY_IP =\nPROXY_PORT =\n' > "$HOME/.config/termux-sms/config"
printf 'TESTIMG' > "$TMP/test.jpg"
if TERMUX_BIN_DIR="$FAKE_BIN" sh "$ROOT/bin/mms-http-send" +15550002222 "$TMP/test.jpg" image/jpeg >/dev/null 2>&1; then
  echo "FAIL: mms-http-send succeeded without FROM_NUMBER"
  exit 1
fi
echo "PASS: mms-http-send refuses unset FROM_NUMBER"

echo "=== 3. mms-http-send: omits --proxy when blank, posts PDU file (not curl), writes no stray -s ==="
TEST_CWD="$TMP/cwd"
mkdir -p "$TEST_CWD"
printf 'FROM_NUMBER = +15550001111\nMMSC = https://mms.example.test\nINTERFACE = rmnet_data1\nPROXY_IP =\nPROXY_PORT =\n' > "$HOME/.config/termux-sms/config"
SEND_JSON="$(cd "$TEST_CWD" && TERMUX_BIN_DIR="$FAKE_BIN" sh "$ROOT/bin/mms-http-send" +15550002222 "$TMP/test.jpg" image/jpeg --json)"
[[ "$(printf '%s' "$SEND_JSON" | jq -r '.status')" == "sent" ]] || { echo "FAIL: expected status=sent, got: $SEND_JSON"; exit 1; }
[[ -f "$TMP/curl-args.txt" ]] || { echo "FAIL: curl was not called"; exit 1; }
ARGS="$(cat "$TMP/curl-args.txt")"
if grep -q -- '--proxy' <<< "$ARGS"; then
  echo "FAIL: curl received --proxy despite blank PROXY_IP/PROXY_PORT: $ARGS"
  exit 1
fi
grep -q -- '--data-binary @.*/mms-pdu\.' <<< "$ARGS" || { echo "FAIL: curl did not receive mms-pdu file: $ARGS"; exit 1; }
if grep -q -- "--data-binary @$FAKE_BIN/curl" <<< "$ARGS"; then
  echo "FAIL: curl --data-binary pointed at curl binary: $ARGS"
  exit 1
fi
[[ ! -e "$TEST_CWD/-s" ]] || { echo "FAIL: stray -s file created in cwd"; exit 1; }
echo "PASS: mms-http-send omits --proxy when blank, posts PDU, no stray -s"

echo "=== 4. mms-http-send: passes --proxy when configured and still posts PDU file ==="
rm -f "$TMP/curl-args.txt"
printf 'FROM_NUMBER = +15550001111\nMMSC = https://mms.example.test\nINTERFACE = rmnet_data1\nPROXY_IP = 198.51.100.10\nPROXY_PORT = 8080\n' > "$HOME/.config/termux-sms/config"
SEND_JSON_P="$(cd "$TEST_CWD" && TERMUX_BIN_DIR="$FAKE_BIN" sh "$ROOT/bin/mms-http-send" +15550002222 "$TMP/test.jpg" image/jpeg --json)"
[[ "$(printf '%s' "$SEND_JSON_P" | jq -r '.status')" == "sent" ]] || { echo "FAIL: expected status=sent with proxy, got: $SEND_JSON_P"; exit 1; }
ARGS_P="$(cat "$TMP/curl-args.txt")"
grep -q -- '--proxy 198.51.100.10:8080' <<< "$ARGS_P" || { echo "FAIL: expected --proxy 198.51.100.10:8080, got: $ARGS_P"; exit 1; }
grep -q -- '--data-binary @.*/mms-pdu\.' <<< "$ARGS_P" || { echo "FAIL: curl did not receive mms-pdu file with proxy: $ARGS_P"; exit 1; }
[[ ! -e "$TEST_CWD/-s" ]] || { echo "FAIL: stray -s file created in cwd with proxy"; exit 1; }
echo "PASS: mms-http-send passes --proxy and posts PDU cleanly"

echo "ALL_TERMUX_SMS_TESTS_PASS=1"
