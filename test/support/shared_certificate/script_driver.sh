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
SCRIPT_NO_RESTART=/usr/local/bin/fetch-shared-certificate-no-restart.sh
SET_BASE=$STORE$PREFIX/$HOST

FAILS=0
OUT=""
RC=0

ok() { echo "ok: $1"; }
bad() { echo "NOT OK: $1"; FAILS=$((FAILS + 1)); }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
assert_ne() { if [ "$1" != "$2" ]; then ok "$3"; else bad "$3 (both '$1')"; fi; }
assert_not_contains() {
  case "$1" in *"$2"*) bad "$3 (found '$2')" ;; *) ok "$3" ;; esac
}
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
echo "$@" >> /tmp/aws.log
if [ -e /tmp/flags/aws_down ]; then
  echo "Could not connect to the endpoint URL" >&2
  exit 255
fi
if [ -e /tmp/flags/aws_hang_ignore_term ]; then
  trap '' TERM
  sleep 1000
fi
if [ "$1 $2" = "ec2 create-image" ]; then
  {
    echo "create-image sees:"
    find /etc/letsencrypt /var/lib/deploy_ex -type f 2> /dev/null | sort
    ls -d /run/save-ami-certificate-stash 2>&1
    echo "end"
  } >> /tmp/create-image.log
  if [ -e /tmp/create_image_fails ]; then echo "create-image failed" >&2; exit 1; fi
  echo '{"ImageId": "ami-test0001"}'
  exit 0
fi
case "$1 $2" in "ssm put-parameter" | "ec2 wait" | "ec2 describe-images") exit 0 ;; esac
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

  cat > /usr/local/bin/mv <<'MV'
#!/usr/bin/env bash
echo "$@" >> /tmp/mv.log
if [ -e /tmp/flags/kill_before_cert_rename ] && [[ "${*: -1}" == */cert.pem ]]; then
  kill -9 "$PPID"
  exit 137
fi
exec /bin/mv "$@"
MV
  chmod 0755 /usr/local/bin/mv

  cat > /usr/local/bin/shred <<'SHRED'
#!/usr/bin/env bash
echo "$@" >> /tmp/shred.log
exec /usr/bin/shred "$@"
SHRED
  chmod 0755 /usr/local/bin/shred

  cat > /usr/local/bin/systemctl <<'SYSTEMCTL'
#!/usr/bin/env bash
if [ "$1" = try-restart ]; then
  live=/etc/letsencrypt/live/app.example.test
  echo "try-restart $2 key=$(sha256sum < $live/privkey.pem) fullchain=$(sha256sum < $live/fullchain.pem) cert=$(sha256sum < $live/cert.pem)" >> /tmp/systemctl.log
fi
exec /usr/bin/systemctl "$@"
SYSTEMCTL
  chmod 0755 /usr/local/bin/systemctl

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
  systemctl stop app.service 2> /dev/null
  rm -f /etc/systemd/system/app.service
  systemctl daemon-reload
  rm -rf "$LIVE" "$STATE" "$STORE" "$METRICS" "$FLAGS"
  mkdir -p "$FLAGS" "$STORE"
}

start_app() {
  printf '[Service]\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/app.service
  systemctl daemon-reload
  systemctl start app.service
}
app_pid() { systemctl show app.service -p MainPID --value; }
live_files() { ls -A "$LIVE" | grep -v '^.deploy_ex_shared_certificate$'; }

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

run_fetch_without_restart() {
  OUT=$($SCRIPT_NO_RESTART 2>&1)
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
  assert_eq "$(live_files | wc -l)" 4 "$2: no temporary files left"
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
  assert_eq "$(live_files | tr '\n' ' ')" "cert.pem chain.pem fullchain.pem privkey.pem " "exactly four files, no leftovers"
  assert_eq "$(stat -c %a "$LIVE/.deploy_ex_shared_certificate")" 600 "the marker save_ami reads is there, root only"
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


# A part that holds anything but certificates is rejected before a file is written.
reject_bad_part() { # <part file in the store> <text to append> <description>
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  local extra=$2
  if [ "$extra" = "@privkey@" ]; then extra=$(cat "$W/b/privkey.pem"); fi
  printf '%s' "$extra" >> "$SET_BASE/sets/beef2/$1"
  run_fetch
  expect_refused "$1 is not made of certificate blocks only" "$3"
  assert_not_contains "$OUT" "PRIVATE KEY" "$3: the key is not printed"
  assert_eq "$(grep -c 'PRIVATE KEY' "$LIVE/chain.pem" "$LIVE/fullchain.pem" "$LIVE/cert.pem" | tr '\n' ' ')" "$LIVE/chain.pem:0 $LIVE/fullchain.pem:0 $LIVE/cert.pem:0 " "$3: no key in a world-readable file"
}

case_q_private_key_in_chain() { reject_bad_part chain "@privkey@" "private key inside chain"; }
case_q2_private_key_in_cert() { reject_bad_part cert "@privkey@" "private key inside cert"; }
case_q3_text_outside_blocks() { reject_bad_part chain "stray text" "text outside the blocks"; }
case_q4_other_block_type() {
  reject_bad_part chain "$(printf -- '-----BEGIN X509 CRL-----\nQUJD\n-----END X509 CRL-----\n')" "another block type"
}

case_r_restart_after_a_new_set() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  start_app
  local first_pid
  first_pid=$(app_pid)
  publish a
  run_fetch
  assert_eq "$RC" 0 "first install"
  assert_ne "$(app_pid)" "$first_pid" "a fresh install restarts the running unit"
  local second_pid
  second_pid=$(app_pid)
  publish b
  run_fetch
  assert_eq "$RC" 0 "new set installed"
  assert_ne "$(app_pid)" "$second_pid" "a new set gives the running unit a new MainPID"
  assert_eq "$(systemctl is-active app.service)" active "and it is running"
}

case_r2_same_set_does_not_restart() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  start_app
  publish a
  run_fetch
  local pid
  pid=$(app_pid)
  run_fetch
  assert_contains "$OUT" "already up to date" "the same pointer again is a no-op"
  assert_eq "$(app_pid)" "$pid" "no restart for the same pointer"
  rm "$LIVE/privkey.pem"
  run_fetch
  assert_contains "$OUT" "shared certificate installed" "a repaired install of the same set"
  assert_eq "$(app_pid)" "$pid" "no restart for the same set"
}

case_r3_stopped_unit_stays_stopped() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  printf '[Service]\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/app.service
  systemctl daemon-reload
  assert_eq "$(systemctl is-active app.service)" inactive "the unit is stopped"
  publish a
  run_fetch
  publish b
  run_fetch
  assert_eq "$RC" 0 "new set installed"
  assert_eq "$(systemctl is-active app.service)" inactive "a stopped unit is not started (try-restart, never restart)"
  assert_ne "$(systemctl is-enabled app.service 2>&1 | tail -1)" enabled "and is not enabled either"
}

case_r4_empty_list_does_not_restart() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  start_app
  publish a
  run_fetch_without_restart
  local pid
  pid=$(app_pid)
  publish b
  run_fetch_without_restart
  assert_eq "$RC" 0 "new set installed"
  assert_eq "$(installed_serial)" beef2 "the new certificate is in place"
  assert_eq "$(app_pid)" "$pid" "an empty restart list restarts nothing"
}

case_s_certificate_files_first_privkey_last() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  publish a
  : > /tmp/mv.log
  run_fetch
  assert_eq "$RC" 0 "installed"
  assert_eq "$(awk '{print $NF}' /tmp/mv.log | grep "^$LIVE/[a-z]*\.pem$" | xargs -n1 basename | tr '\n' ' ')" \
    "cert.pem chain.pem fullchain.pem privkey.pem " "renames: certificate files, then fullchain.pem, privkey.pem last"
}

case_t_aws_that_ignores_term_is_killed() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  install_old a
  touch $FLAGS/aws_hang_ignore_term
  local start=$SECONDS
  OUT=$(DEPLOY_EX_AWS_TIMEOUT=2 timeout 60 $SCRIPT 2>&1)
  RC=$?
  local elapsed=$((SECONDS - start))
  rm -f $FLAGS/aws_hang_ignore_term
  if [ "$elapsed" -lt 30 ]; then ok "an aws that ignores TERM is bounded (${elapsed}s)"; else bad "took ${elapsed}s (rc $RC)"; fi
  expect_refused "could not read" "aws hangs and ignores TERM"
}

case_u_stale_work_directory_is_shredded_and_removed() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  mkdir -p "$LIVE/.fetch.stale"
  echo "left by a killed fetch" > "$LIVE/.fetch.stale/privkey.pem"
  publish a
  : > /tmp/shred.log
  run_fetch
  assert_eq "$RC" 0 "installed"
  assert_eq "$(ls -A "$LIVE" | grep -c '^\.fetch\.')" 0 "the stale work directory is gone"
  assert_contains "$(cat /tmp/shred.log)" "$LIVE/.fetch.stale/privkey.pem" "its key file was shredded before the directory was removed"
  assert_not_contains "$OUT" "find:" "nothing is printed about the cleanup"
  assert_not_contains "$OUT" "missing argument" "no find error"
}

case_v_up_to_date_verifies_the_installed_pair() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  publish a
  run_fetch
  cp "$W/b/privkey.pem" "$LIVE/privkey.pem"
  run_fetch
  assert_eq "$RC" 0 "a foreign key at the same Version"
  assert_contains "$OUT" "does not verify" "is not 'up to date'"
  assert_eq "$(sha256sum < "$LIVE/privkey.pem")" "$(sha256sum < "$W/a/privkey.pem")" "the published key is back"
  echo garbage > "$LIVE/fullchain.pem"
  run_fetch
  assert_contains "$OUT" "does not verify" "a damaged fullchain.pem is not 'up to date'"
  assert_eq "$(cat "$LIVE/cert.pem" "$LIVE/chain.pem" | sha256sum)" "$(sha256sum < "$LIVE/fullchain.pem")" "fullchain.pem is rebuilt"
}


# A block labelled CERTIFICATE whose body is a private key's base64 (three shapes).
mislabelled_key_body() { sed '/^-----/d' "$W/b/privkey.pem"; }

reject_mislabelled() { # <description> <file content in the store's chain part, built by the caller>
  assert_not_contains "$OUT" "$(mislabelled_key_body | head -1 | cut -c1-20)" "$1: the key text is not printed"
}

case_q5_key_labelled_certificate_appended() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  { printf -- '-----BEGIN CERTIFICATE-----\n'; mislabelled_key_body; printf -- '-----END CERTIFICATE-----\n'; } >> "$SET_BASE/sets/beef2/chain"
  run_fetch
  expect_refused "chain is not made of certificate blocks only" "key body labelled CERTIFICATE, appended to the chain"
  reject_mislabelled "appended"
}

case_q6_key_labelled_certificate_first() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  { printf -- '-----BEGIN CERTIFICATE-----\n'; mislabelled_key_body; printf -- '-----END CERTIFICATE-----\n'; cat "$W/b/chain.pem"; } > "$SET_BASE/sets/beef2/chain"
  run_fetch
  expect_refused "chain is not made of certificate blocks only" "key body labelled CERTIFICATE, first in the chain"
  reject_mislabelled "first"
}

case_q7_key_labelled_certificate_on_one_line() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  { cat "$W/b/chain.pem"; printf -- '-----BEGIN CERTIFICATE-----%s-----END CERTIFICATE-----\n' "$(mislabelled_key_body | tr -d '\n')"; } > "$SET_BASE/sets/beef2/chain"
  run_fetch
  expect_refused "chain is not made of certificate blocks only" "key body labelled CERTIFICATE, on the BEGIN line"
  reject_mislabelled "one line"
}

case_w_marker_is_on_disk_before_any_key_file() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  for name in a b; do
    : > /tmp/mv.log
    publish $name
    run_fetch
    assert_eq "$RC" 0 "set $name installed"
    assert_eq "$(awk '{print $NF}' /tmp/mv.log | grep "^$LIVE/" | xargs -n1 basename | head -2 | tr '\n' ' ')" \
      ".deploy_ex_shared_certificate cert.pem " "set $name: the marker is renamed into place before the first key file"
    assert_eq "$(awk '{print $NF}' /tmp/mv.log | grep "^$LIVE/" | xargs -n1 basename | grep -n -x -e .deploy_ex_shared_certificate -e privkey.pem | head -1 | cut -d: -f2)" \
      .deploy_ex_shared_certificate "set $name: the marker comes before privkey.pem"
  done
}

case_x_a_fetch_killed_before_the_renames_leaves_the_old_key_and_a_marker() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  rm -f "$LIVE/.deploy_ex_shared_certificate"
  publish b
  touch $FLAGS/kill_before_cert_rename
  run_fetch
  rm -f $FLAGS/kill_before_cert_rename
  assert_ne "$RC" 0 "the fetch was killed"
  assert_eq "$(snapshot)" "$BEFORE" "the old key files are intact"
  assert_eq "$(test -e "$LIVE/.deploy_ex_shared_certificate" && echo present)" present "the marker is already there"
  assert_eq "$(ls -A "$LIVE" | grep -c '^\.fetch\.')" 1 "the killed fetch left its work directory"
  run_fetch
  assert_eq "$RC" 0 "the next fetch installs"
  assert_eq "$(installed_serial)" beef2 "the new set is in place"
  assert_eq "$(ls -A "$LIVE" | grep -c '^\.fetch\.')" 0 "and the stale work directory is gone"
}

case_y_restart_happens_after_all_four_renames() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  start_app
  publish a
  run_fetch
  publish b
  : > /tmp/systemctl.log
  run_fetch
  assert_eq "$RC" 0 "new set installed"
  assert_eq "$(cat /tmp/systemctl.log)" \
    "try-restart app key=$(sha256sum < "$W/b/privkey.pem") fullchain=$(cat "$W/b/cert.pem" "$W/b/chain.pem" | sha256sum) cert=$(sha256sum < "$W/b/cert.pem")" \
    "at the moment of the restart all of the new key, certificate and fullchain are in place"
}

case_z_a_marker_that_cannot_be_written_stops_the_fetch_first() {
  reset
  issue ca1 int1 a 0abc1 "-1 day" "+60 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  install_old a
  publish b
  mkdir "$LIVE/.deploy_ex_shared_certificate.tmp"
  : > /tmp/aws.log
  : > /tmp/mv.log
  run_fetch
  assert_eq "$RC" 1 "exit 1"
  assert_contains "$OUT" "ERROR: shared certificate not fetched: could not write the marker" "the error line names the marker"
  assert_eq "$(snapshot)" "$BEFORE" "old files kept"
  assert_eq "$(wc -c < /tmp/aws.log | tr -d ' ')" 0 "no SSM read happened"
  assert_not_contains "$(cat /tmp/mv.log)" "cert.pem" "no key file was renamed"
  assert_eq "$(installed_serial)" abc1 "the old certificate is still the installed one"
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
  systemctl start shared-certificate-fetch.service
  assert_eq "$?" 0 "the service runs the script and succeeds"
  assert_eq "$(installed_serial)" abc1 "the unit installed the certificate"
  local app_pid
  app_pid=$(systemctl show app.service -p MainPID --value)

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
# run <function> [args]: one helper of this file, for tests that drive their own steps
if [ "$case_name" = run ]; then
  shift
  "$@"
  exit $?
fi
"case_$case_name"
[ "$FAILS" -eq 0 ]
