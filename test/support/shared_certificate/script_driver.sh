#!/usr/bin/env bash
# Runs inside a throwaway systemd container (see shared_certificate_script_test.exs).
#   script_driver.sh setup        builds two CAs, the stand-in `aws` and an openssl wrapper
#   script_driver.sh <case>       runs one case; prints "ok: ..." / "NOT OK: ..."; exit 1 on any NOT OK
# All keys and certificates are generated here with openssl; none is committed.
set -u

W=/tmp/pki
STORE=/tmp/store
FLAGS=/tmp/flags
HOST=app.example.test
PREFIX=/example/certificates/test
LIVE=/etc/letsencrypt/live/$HOST
STATE=/var/lib/deploy_ex/shared-certificate
METRICS=/var/lib/prometheus/node-exporter
SCRIPT=/usr/local/bin/fetch-shared-certificate.sh
SET_BASE=$STORE$PREFIX/$HOST

FAILS=0
OUT=""
RC=0

ok() { echo "ok: $1"; }
bad() { echo "NOT OK: $1"; FAILS=$((FAILS + 1)); }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
assert_ne() { if [ "$1" != "$2" ]; then ok "$3"; else bad "$3 (both '$1')"; fi; }
assert_contains() {
  case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 (wanted '$2' in: $1)" ;; esac
}

# ---------------------------------------------------------------- setup

setup() {
  mkdir -p $W $FLAGS $STORE /usr/local/bin
  cat > /usr/local/bin/aws <<'AWS'
#!/usr/bin/env bash
# Stand-in for the aws CLI: serves parameters from files under /tmp/store.
STORE=/tmp/store
if [ -e /tmp/flags/aws_down ]; then
  echo "Could not connect to the endpoint URL" >&2
  exit 255
fi
[ "$1 $2" = "ssm get-parameter" ] || [ "$1 $2" = "ssm get-parameters-by-path" ] || { echo "unsupported: $*" >&2; exit 2; }
sub=$2
shift 2
name="" query="" path=""
while [ $# -gt 0 ]; do
  case "$1" in
    --name) name=$2; shift 2 ;;
    --path) path=$2; shift 2 ;;
    --query) query=$2; shift 2 ;;
    --region | --output) shift 2 ;;
    *) shift ;;
  esac
done
if [ "$sub" = "get-parameters-by-path" ]; then
  ls "$STORE$path" 2>/dev/null | tr '\n' ' '
  exit 0
fi
file="$STORE$name"
if [ ! -f "$file" ]; then
  echo "An error occurred (ParameterNotFound) when calling the GetParameter operation: $name" >&2
  exit 254
fi
case "$query" in
  Parameter.Value) cat "$file" ;;
  'Parameter.[Value,Version]') printf '%s\t%s\n' "$(cat "$file")" "$(cat "$file.version")" ;;
  *) echo "unsupported query: $query" >&2; exit 2 ;;
esac
AWS
  chmod 0755 /usr/local/bin/aws

  cat > /usr/local/bin/openssl <<'WRAPPER'
#!/usr/bin/env bash
if [ -e /tmp/flags/openssl_hang ]; then exec sleep 1000; fi
exec /usr/bin/openssl "$@"
WRAPPER
  chmod 0755 /usr/local/bin/openssl

  new_ca ca1
  new_ca ca2
  cp $W/ca1/root.pem /usr/local/share/ca-certificates/test-root-ca1.crt
  update-ca-certificates > /dev/null 2>&1 || { echo "NOT OK: update-ca-certificates"; exit 1; }
  echo "setup done"
}

new_ca() {
  local ca=$1 dir=$W/$1
  mkdir -p "$dir"
  /usr/bin/openssl ecparam -name prime256v1 -genkey -noout -out "$dir/root.key"
  /usr/bin/openssl req -x509 -new -key "$dir/root.key" -subj "/CN=Test Root $ca" -days 3650 -out "$dir/root.pem"
  new_intermediate "$ca" int1 "$RANDOM$RANDOM"
  new_intermediate "$ca" int2 "$RANDOM$RANDOM"
}

new_intermediate() {
  local dir=$W/$1 name=$2 serial=$3
  /usr/bin/openssl ecparam -name prime256v1 -genkey -noout -out "$dir/$name.key"
  /usr/bin/openssl req -new -key "$dir/$name.key" -subj "/CN=Test Intermediate $name $1" -out "$dir/$name.csr"
  printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' > "$dir/ca.ext"
  /usr/bin/openssl x509 -req -in "$dir/$name.csr" -CA "$dir/root.pem" -CAkey "$dir/root.key" \
    -set_serial "0x$serial" -days 3000 -extfile "$dir/ca.ext" -out "$dir/$name.pem" 2> /dev/null
}

# issue <ca> <intermediate> <name> <serial hex> <not_before> <not_after>
issue() {
  local ca=$1 int=$2 name=$3 serial=$4 from=$5 to=$6 dir=$W/$3
  mkdir -p "$dir"
  /usr/bin/openssl ecparam -name prime256v1 -genkey -noout -out "$dir/privkey.pem"
  /usr/bin/openssl req -new -key "$dir/privkey.pem" -subj "/CN=$HOST" -out "$dir/leaf.csr"
  printf 'basicConstraints=CA:FALSE\nsubjectAltName=DNS:%s\n' "$HOST" > "$dir/leaf.ext"
  /usr/bin/openssl x509 -req -in "$dir/leaf.csr" -CA "$W/$ca/$int.pem" -CAkey "$W/$ca/$int.key" \
    -set_serial "0x$serial" -not_before "$(stamp "$from")" -not_after "$(stamp "$to")" \
    -extfile "$dir/leaf.ext" -out "$dir/cert.pem" 2> /dev/null
  cp "$W/$ca/$int.pem" "$dir/chain.pem"
  echo "$serial" > "$dir/set_id"
}

stamp() { date -u -d "$1" +%Y%m%d%H%M%SZ; }

# ---------------------------------------------------------------- store

reset() {
  rm -rf "$LIVE" "$STATE" "$STORE" "$METRICS" "$FLAGS"
  mkdir -p "$FLAGS" "$STORE"
}

# set_pointer <set_id> <rollback> [version]; without a version the stored one is incremented
set_pointer() {
  local file=$SET_BASE/current version=${3:-}
  mkdir -p "$SET_BASE"
  if [ -z "$version" ]; then version=$(( $(cat "$file.version" 2> /dev/null || echo 0) + 1 )); fi
  printf '{"set_id": "%s", "rollback": %s}' "$1" "$2" > "$file"
  echo "$version" > "$file.version"
}

# publish_parts <name> <set_id>: the four parts of a set under sets/<set_id>/
publish_parts() {
  local name=$1 sid=$2 dir=$SET_BASE/sets/$2
  mkdir -p "$dir"
  cp "$W/$name/cert.pem" "$dir/cert"
  cp "$W/$name/chain.pem" "$dir/chain"
  cp "$W/$name/privkey.pem" "$dir/privkey"
  date -u -d "$(/usr/bin/openssl x509 -in "$W/$name/cert.pem" -noout -enddate | cut -d= -f2)" +%Y-%m-%dT%H:%M:%SZ > "$dir/not_after"
}

# publish <name> [rollback] [version]
publish() {
  local sid
  sid=$(cat "$W/$1/set_id")
  publish_parts "$1" "$sid"
  set_pointer "$sid" "${2:-false}" "${3:-}"
}

run_fetch() {
  OUT=$($SCRIPT 2>&1)
  RC=$?
}

snapshot() { (cd "$LIVE" && sha256sum cert.pem chain.pem fullchain.pem privkey.pem 2>&1); }
inodes() { (cd "$LIVE" && stat -c %i cert.pem chain.pem fullchain.pem privkey.pem 2>&1); }
installed_serial() { /usr/bin/openssl x509 -in "$LIVE/cert.pem" -noout -serial | sed 's/serial=//' | tr 'A-F' 'a-f' | sed 's/^0*//'; }

expect_refused() { # <substring> <description>; old files must be untouched, snapshot taken before
  assert_eq "$RC" 1 "$2: exit 1"
  assert_contains "$OUT" "ERROR: shared certificate not fetched:" "$2: error line on stdout"
  assert_contains "$OUT" "$1" "$2: reason names the check"
  assert_eq "$(snapshot)" "$BEFORE" "$2: old files kept"
  assert_eq "$(ls -A "$LIVE" | wc -l)" 4 "$2: no temporary files left"
}

install_old() { # <name>: install it and take the snapshot every refusal is compared against
  publish "$1"
  run_fetch
  assert_eq "$RC" 0 "old set installed"
  BEFORE=$(snapshot)
}

# ---------------------------------------------------------------- cases

case_a_fetch_ok() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  publish a
  run_fetch
  assert_eq "$RC" 0 "exit 0"
  assert_contains "$OUT" "shared certificate installed" "reports the install"
  assert_eq "$(ls -A "$LIVE" | tr '\n' ' ')" "cert.pem chain.pem fullchain.pem privkey.pem " "exactly four files, no leftovers"
  assert_eq "$(cat "$LIVE/cert.pem" "$LIVE/chain.pem" | sha256sum)" "$(sha256sum < "$LIVE/fullchain.pem")" "fullchain.pem is cert.pem + chain.pem byte for byte"
  assert_eq "$(sha256sum < "$LIVE/cert.pem")" "$(sha256sum < "$W/a/cert.pem")" "cert.pem is the published certificate"
  assert_eq "$(stat -c %a "$LIVE/cert.pem" "$LIVE/chain.pem" "$LIVE/fullchain.pem" | tr '\n' ' ')" "644 644 644 " "certificate files are 0644"
  assert_eq "$(stat -c %a "$LIVE/privkey.pem")" 600 "privkey.pem is 0600"
  assert_eq "$(stat -c %a "$STATE")" 700 "state directory is root only"
  assert_eq "$(cat "$STATE/$HOST.version")" 1 "pointer Version stored"
  local end_epoch
  end_epoch=$(date -u -d "$(/usr/bin/openssl x509 -in "$W/a/cert.pem" -noout -enddate | cut -d= -f2)" +%s)
  assert_eq "$(grep '^deploy_ex_certificate_not_after_seconds' "$METRICS/deploy_ex_certificate_$HOST.prom")" \
    "deploy_ex_certificate_not_after_seconds{host=\"$HOST\"} $end_epoch" "metric written"
}

case_b_ssm_unreachable() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  install_old a
  touch $FLAGS/aws_down
  run_fetch
  expect_refused "could not read" "SSM unreachable"
  assert_contains "$(journalctl -t fetch-shared-certificate --no-pager 2> /dev/null)" "ERROR: shared certificate not fetched" "error is in the journal (logger)"
}

case_c_key_mismatch() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  cp "$W/a/privkey.pem" "$SET_BASE/sets/beef2/privkey"
  run_fetch
  expect_refused "private key does not match" "key does not match"
}

case_d_expired() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-40 days" "-2 days"
  install_old a
  publish b
  run_fetch
  expect_refused "certificate has expired" "expired certificate"
}

case_d2_chain_does_not_validate() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  issue ca2 int1 foreign 7777 "-1 day" "+90 days"
  install_old a
  publish b
  cp "$W/foreign/chain.pem" "$SET_BASE/sets/beef2/chain"
  run_fetch
  expect_refused "chain does not validate" "chain from another CA"
}

case_d2_untrusted_root() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca2 int1 foreign 7777 "-1 day" "+90 days"
  install_old a
  publish foreign
  run_fetch
  expect_refused "chain does not validate" "certificate of a root nobody trusts"
}

case_d3_serial_differs_from_set_id() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish_parts b 2222
  set_pointer 2222 false
  run_fetch
  expect_refused "is not the pointer's set id" "mixed set (serial differs from set_id)"
}

case_d4_older_than_installed() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+30 days"
  install_old a
  publish b
  run_fetch
  expect_refused "ends before the installed certificate" "older set without the rollback marker"
}

case_d5_missing_part() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  rm "$SET_BASE/sets/beef2/chain"
  run_fetch
  expect_refused "beef2/chain" "set with a missing part"
}

case_d6_different_intermediate() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  cp "$W/ca1/int2.pem" "$SET_BASE/sets/beef2/chain"
  run_fetch
  expect_refused "chain does not validate" "chain of a different intermediate under the same root"
}

case_e_hanging_installed_certificate() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  rm "$LIVE/cert.pem"
  mkfifo "$LIVE/cert.pem"
  publish b
  local start=$SECONDS
  run_fetch
  local elapsed=$((SECONDS - start))
  assert_eq "$RC" 0 "an unreadable installed certificate does not block the new set"
  if [ "$elapsed" -lt 20 ]; then ok "bounded by timeout (${elapsed}s)"; else bad "took ${elapsed}s"; fi
  assert_eq "$(installed_serial)" beef2 "the new certificate replaced the FIFO"
}

case_e2_hanging_openssl() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  touch $FLAGS/openssl_hang
  local start=$SECONDS
  run_fetch
  local elapsed=$((SECONDS - start))
  rm -f $FLAGS/openssl_hang
  if [ "$elapsed" -lt 20 ]; then ok "bounded by timeout (${elapsed}s)"; else bad "took ${elapsed}s"; fi
  expect_refused "openssl timed out" "openssl hangs"
}

case_g_rollback_marker() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+30 days"
  install_old a
  publish b true
  run_fetch
  assert_eq "$RC" 0 "pointer moved back with rollback true installs the older set"
  assert_eq "$(installed_serial)" beef2 "the older certificate is installed"
  assert_eq "$(cat "$STATE/$HOST.version")" 2 "its pointer Version is stored"
}

case_i_replay_lower_version() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+30 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  publish a false 5
  run_fetch
  assert_eq "$RC" 0 "set a installed at pointer Version 5"
  BEFORE=$(snapshot)
  publish b false 3
  run_fetch
  expect_refused "lower than the applied Version 5" "pointer Version not higher than the stored one"
}

case_j_fresh_node_applies_current() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  publish a false 1
  assert_eq "$(ls "$STATE" 2> /dev/null | wc -l)" 0 "no stored version"
  run_fetch
  assert_eq "$RC" 0 "a node with no stored version applies whatever current says"
  assert_eq "$(installed_serial)" abc1 "the pointed set is installed"
  rm "$STATE/$HOST.version"
  echo 10 > "$STATE/$HOST.version"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  publish b false 1
  run_fetch
  assert_eq "$RC" 1 "recreated pointer (Version 1) against stored 10 is refused"
  rm "$STATE/$HOST.version"
  run_fetch
  assert_eq "$RC" 0 "after the stored version file is removed the node applies current again"
  assert_eq "$(installed_serial)" beef2 "recovery installed the pointed set"
}

case_k_same_version_is_a_noop() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  publish a
  run_fetch
  local before_inodes
  before_inodes=$(inodes)
  run_fetch
  assert_eq "$RC" 0 "second run succeeds"
  assert_contains "$OUT" "already up to date" "second run is a no-op"
  assert_eq "$(inodes)" "$before_inodes" "no file was touched"
  rm "$LIVE/privkey.pem"
  run_fetch
  assert_eq "$RC" 0 "equal Version with a missing key reinstalls"
  assert_eq "$(stat -c %a "$LIVE/privkey.pem")" 600 "key is back with mode 0600"
}

case_m_files_are_replaced_by_rename() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  publish a
  run_fetch
  local before_inodes
  before_inodes=$(inodes)
  publish b
  run_fetch
  assert_eq "$RC" 0 "newer set installed"
  local line_before line_after index=0
  while read -r line_before; do
    index=$((index + 1))
    line_after=$(inodes | sed -n "${index}p")
    assert_ne "$line_after" "$line_before" "file $index is a new inode (mv, not an in-place write)"
  done <<< "$before_inodes"
}

case_p_pointer_chooses_the_set() {
  reset
  issue ca1 int1 y 1111 "-1 day" "+60 days"
  issue ca1 int1 x ffff "-1 day" "+90 days"
  publish_parts x ffff
  publish y
  run_fetch
  assert_eq "$RC" 0 "fetch succeeds"
  assert_eq "$(installed_serial)" 1111 "the set the pointer names is installed, not the newest set in the store"
}

case_f_units() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  publish a
  cp /opt/sc-test/units/* /etc/systemd/system/
  systemctl daemon-reload
  systemd-analyze verify /etc/systemd/system/shared-certificate-fetch.service /etc/systemd/system/shared-certificate-fetch.timer
  assert_eq "$?" 0 "systemd-analyze verify accepts both units"
  assert_contains "$(cat /etc/systemd/system/shared-certificate-fetch.timer)" "Persistent=false" "timer file says Persistent=false"
  assert_eq "$(systemctl show shared-certificate-fetch.timer -p Persistent --value)" no "systemd loaded Persistent=no"
  assert_contains "$(systemctl show shared-certificate-fetch.timer -p TimersCalendar --value)" "OnCalendar=*-*-* 00:00:00" "daily"
  assert_eq "$(systemctl show shared-certificate-fetch.timer -p RandomizedDelayUSec --value)" 1h "RandomizedDelaySec=1h"

  printf '[Service]\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/app.service
  systemctl daemon-reload
  systemctl start app.service
  local app_pid
  app_pid=$(systemctl show app.service -p MainPID --value)

  systemctl start shared-certificate-fetch.service
  assert_eq "$?" 0 "the service runs the script and succeeds"
  assert_eq "$(installed_serial)" abc1 "the unit installed the certificate"

  touch $FLAGS/aws_down
  systemctl start shared-certificate-fetch.service
  assert_ne "$?" 0 "a failed fetch is a failed unit"
  assert_eq "$(systemctl is-failed shared-certificate-fetch.service)" failed "unit is failed"
  assert_eq "$(systemctl show app.service -p MainPID --value)" "$app_pid" "nothing restarted the app"
  systemctl stop app.service
}

# ---------------------------------------------------------------- main

case_name=${1:-}
if [ "$case_name" = setup ]; then
  setup
  exit 0
fi
"case_$case_name"
[ "$FAILS" -eq 0 ]
