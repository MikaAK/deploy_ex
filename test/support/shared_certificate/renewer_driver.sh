#!/usr/bin/env bash
# Runs inside a throwaway systemd container (see certificate_renewer_script_test.exs).
#   renewer_driver.sh setup        builds two CAs and the stand-ins for `aws` and `certbot`
#   renewer_driver.sh <case>       runs one case; prints "ok: ..." / "NOT OK: ..."; exit 1 on any NOT OK
# All keys, certificates and tokens are generated or made up here; none is committed,
# and nothing reaches AWS or an ACME server: `aws` is a directory, `certbot` writes files.
set -u

W=/tmp/pki
STORE=/opt/store
FLAGS=/tmp/flags
HOST=app.example.test
HOST2=two.example.test
PREFIX=/example/certificates/test
PBASE=$STORE$PREFIX
SBASE=$STORE$PREFIX-staging
ROOT=$PREFIX/$HOST
SCRIPT=/usr/local/bin/renew-certificates-to-ssm.sh
NODE=/usr/local/bin/fetch-shared-certificate.sh
LIVE=/etc/letsencrypt/live/$HOST
STATE=/var/lib/deploy_ex/shared-certificate
METRICS=/var/lib/prometheus/node-exporter
FAKE_TOKEN=fake-token-k7q2m9

FAILS=0
OUT=""
RC=0
declare -A RENV

ok() { echo "ok: $1"; }
bad() { echo "NOT OK: $1"; FAILS=$((FAILS + 1)); }
assert_eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
assert_ne() { if [ "$1" != "$2" ]; then ok "$3"; else bad "$3 (both '$1')"; fi; }
assert_contains() { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 (wanted '$2' in: $1)" ;; esac; }
assert_not_contains() { case "$1" in *"$2"*) bad "$3 (found '$2')" ;; *) ok "$3" ;; esac; }
assert_absent() { if [ ! -e "$1" ]; then ok "$2"; else bad "$2 ($1 exists)"; fi; }
assert_present() { if [ -e "$1" ]; then ok "$2"; else bad "$2 ($1 is missing)"; fi; }

# ---------------------------------------------------------------- setup

setup() {
  mkdir -p $W $FLAGS $STORE /usr/local/bin
  cat > /usr/local/bin/aws <<'AWS'
#!/usr/bin/env bash
# Stand-in for the aws CLI: a Parameter Store in a directory. Every call is recorded;
# values given on the command line (not as file://) are recorded as literals.
STORE=/opt/store
FLAGS=/tmp/flags
echo "$*" >> /tmp/aws.calls
echo "aws $(env | cut -d= -f1 | sort | tr '\n' ' ')" >> /tmp/env.log
[ -e $FLAGS/aws_down ] && { echo "Could not connect to the endpoint URL" >&2; exit 255; }
[ -e $FLAGS/aws_hang_ignore_term ] && { exec > /dev/null 2>&1; trap '' TERM; sleep 1000; }
[ "$1" = ssm ] || { echo "unsupported service: $*" >&2; exit 2; }
sub=$2
shift 2
name="" path="" query="" type="String" key_id="" value_arg="" mode="none" recursive=""
while [ $# -gt 0 ]; do
  case "$1" in
    --name) name=$2; shift 2 ;;
    --path) path=$2; shift 2 ;;
    --query) query=$2; shift 2 ;;
    --type) type=$2; shift 2 ;;
    --key-id) key_id=$2; shift 2 ;;
    --value) value_arg=$2; shift 2 ;;
    --overwrite) mode=overwrite; shift ;;
    --no-overwrite) mode=no-overwrite; shift ;;
    --recursive) recursive=1; shift ;;
    --region | --output) shift 2 ;;
    --with-decryption) shift ;;
    *) echo "unsupported option: $1" >&2; exit 2 ;;
  esac
done
not_found() { echo "An error occurred (ParameterNotFound) when calling the $1 operation: Parameter $2 not found." >&2; exit 254; }
counter() { # <file>: increments and prints
  local n=$(( $(cat "$1" 2> /dev/null || echo 0) + 1 ))
  echo "$n" > "$1"
  echo "$n"
}
kill_renewer() { kill -9 "$(cat $FLAGS/renewer_pid)"; exit 137; }
file="$STORE$name"
case "$sub" in
  get-parameter)
    [ -f "$file" ] || not_found GetParameter "$name"
    case "$query" in
      Parameter.Value) printf '%s\n' "$(cat "$file")" ;;
      'Parameter.[Value,Version]') printf '%s\t%s\n' "$(cat "$file")" "$(cat "$file.version")" ;;
      *) echo "unsupported query: $query" >&2; exit 2 ;;
    esac
    ;;
  get-parameters-by-path)
    [ "$query" = 'Parameters[].Name' ] || { echo "unsupported query: $query" >&2; exit 2; }
    [ -n "$recursive" ] || { echo "the stand-in only lists recursively" >&2; exit 2; }
    find "$STORE$path" -type f ! -name '*.version' ! -name '*.type' 2> /dev/null | sed "s#^$STORE##" | sort | paste -sd'\t' -
    ;;
  put-parameter)
    n=$(counter /tmp/put_count)
    [ -e $FLAGS/kill_before_put ] && [ "$(cat $FLAGS/kill_before_put)" = "$n" ] && kill_renewer
    if [ -e $FLAGS/fail_put ] && [ "$(cat $FLAGS/fail_put)" = "$n" ]; then
      echo "An error occurred (AccessDeniedException) when calling the PutParameter operation: not authorized" >&2
      exit 254
    fi
    case "$value_arg" in
      file://*)
        src=${value_arg#file://}
        [ -f "$src" ] || { echo "Error parsing parameter '--value': Unable to load paramfile $value_arg" >&2; exit 252; }
        echo "$(stat -c %a "$src") $name" >> /tmp/put_modes
        ;;
      *)
        echo "literal --value on the command line for $name" >> /tmp/literal_value_args
        src=$(mktemp)
        printf '%s' "$value_arg" > "$src"
        ;;
    esac
    if [ "$(wc -c < "$src")" -gt 4096 ]; then
      echo "An error occurred (ValidationException) when calling the PutParameter operation: Standard tier parameters are limited to 4096 bytes" >&2
      exit 254
    fi
    if [ -e "$file" ] && [ "$mode" != overwrite ]; then
      echo "An error occurred (ParameterAlreadyExists) when calling the PutParameter operation: The parameter already exists." >&2
      exit 254
    fi
    mkdir -p "$(dirname "$file")"
    version=$(( $(cat "$file.version" 2> /dev/null || echo 0) + 1 ))
    cp "$src" "$file"
    echo "$version" > "$file.version"
    echo "$type ${key_id:--}" > "$file.type"
    echo "PUT $name $type $mode ${key_id:--}" >> /tmp/ops.log
    [ -e $FLAGS/kill_after_put ] && [ "$(cat $FLAGS/kill_after_put)" = "$n" ] && kill_renewer
    case "$name" in */current) [ -e $FLAGS/after_current_put_hook ] && bash $FLAGS/after_current_put_hook ;; esac
    echo "{\"Version\": $version, \"Tier\": \"Standard\"}"
    ;;
  delete-parameter)
    n=$(counter /tmp/delete_count)
    [ -e $FLAGS/kill_before_delete ] && [ "$(cat $FLAGS/kill_before_delete)" = "$n" ] && kill_renewer
    [ -f "$file" ] || not_found DeleteParameter "$name"
    rm -f "$file" "$file.version" "$file.type"
    rmdir -p --ignore-fail-on-non-empty "$(dirname "$file")" 2> /dev/null
    echo "DELETE $name" >> /tmp/ops.log
    ;;
  *) echo "unsupported: $sub" >&2; exit 2 ;;
esac
AWS
  chmod 0755 /usr/local/bin/aws

  cat > /usr/local/bin/certbot <<'CERTBOT'
#!/usr/bin/env bash
# Stand-in for certbot: records its arguments, environment variable NAMES and the files it was
# given. `register` creates an account only; `certonly` writes a certificate made by the driver
# (flags/fixture, or flags/fixture.<cert-name>).
FLAGS=/tmp/flags
args=("$@")
config="" cred="" name=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config-dir) config=$2; shift 2 ;;
    --dns-cloudflare-credentials) cred=$2; shift 2 ;;
    --cert-name) name=$2; shift 2 ;;
    *) shift ;;
  esac
done
echo "certbot $(env | cut -d= -f1 | sort | tr '\n' ' ')" >> /tmp/env.log
echo $$ > /tmp/certbot.pid
{
  printf 'ARGV'
  printf ' [%s]' "${args[@]}"
  echo
  echo "CONFIG_DIR $config"
} >> /tmp/certbot.calls

account_dir=$(find "$config/accounts" -mindepth 3 -maxdepth 3 -type d 2> /dev/null | head -1)
if [ "${args[0]}" = register ]; then
  echo "REGISTER" >> /tmp/ops.log
  account_dir=$config/accounts/acme-v02.api.letsencrypt.org/directory/0123abcd
  mkdir -p "$account_dir"
  echo "{\"body\": {}, \"uri\": \"https://acme.example.test/acct/1\"}" > "$account_dir/regr.json"
  echo "{\"creation_host\": \"example\"}" > "$account_dir/meta.json"
  if [ -e $FLAGS/account_big ]; then
    head -c 6000 /dev/urandom | base64 -w0 > "$account_dir/private_key.json"
  else
    echo "{\"ACCOUNT_KEY_MARKER\": \"$RANDOM$RANDOM$RANDOM\"}" > "$account_dir/private_key.json"
  fi
  echo "ACCOUNT registered $(sha256sum < "$account_dir/private_key.json" | cut -c1-16)" >> /tmp/certbot.calls
  exit 0
fi

{
  echo "CRED $cred"
  echo "CRED_MODE $(stat -c %a "$cred")"
  echo "CRED_DIR_MODE $(stat -c %a "$(dirname "$cred")")"
  echo "WORK_DIR_MODE $(stat -c %a "$(dirname "$(dirname "$cred")")")"
  echo "CRED_CONTENT $(cat "$cred")"
} >> /tmp/certbot.calls
echo "CERTBOT $name" >> /tmp/ops.log
if [ -e $FLAGS/certbot_hang ]; then exec > /dev/null 2>&1; trap '' TERM; sleep 1000; fi
if [ -e $FLAGS/certbot_fail ] || [ -e "$FLAGS/certbot_fail.$name" ]; then
  echo "Challenge failed for domain $name" >&2
  echo "dns_cloudflare_api_token = $(sed 's/^[^=]*= //' "$cred")" >&2
  echo "-----BEGIN PRIVATE KEY-----" >&2
  exit 1
fi
if [ -n "$account_dir" ]; then
  echo "ACCOUNT restored $(sha256sum < "$account_dir/private_key.json" | cut -c1-16)" >> /tmp/certbot.calls
else
  echo "certonly found no account" >&2
  exit 1
fi
fixture=$(cat "$FLAGS/fixture.$name" 2> /dev/null || cat "$FLAGS/fixture")
source_dir=/tmp/pki/$fixture
archive=$config/archive/$name
live=$config/live/$name
mkdir -p "$archive" "$live"
cp "$source_dir/cert.pem" "$archive/cert1.pem"
cp "$source_dir/chain.pem" "$archive/chain1.pem"
cp "$source_dir/privkey.pem" "$archive/privkey1.pem"
chmod 0644 "$archive/privkey1.pem"
cat "$archive/cert1.pem" "$archive/chain1.pem" > "$archive/fullchain1.pem"
for file in cert chain fullchain privkey; do ln -sf "../../archive/$name/${file}1.pem" "$live/$file.pem"; done
echo "Successfully received certificate."
CERTBOT
  chmod 0755 /usr/local/bin/certbot

  cat > /usr/local/bin/openssl <<'WRAPPER'
#!/usr/bin/env bash
# flags/openssl_hang holds a glob matched against the arguments: only those calls hang, and ignore TERM.
if [ -s /tmp/flags/openssl_hang ]; then
  # shellcheck disable=SC2254
  case "$*" in $(cat /tmp/flags/openssl_hang)) exec > /dev/null 2>&1; trap '' TERM; sleep 1000 ;; esac
fi
exec /usr/bin/openssl "$@"
WRAPPER
  chmod 0755 /usr/local/bin/openssl

  cat > /usr/local/bin/python3 <<'PYWRAPPER'
#!/usr/bin/env bash
# flags/python_hang holds a glob matched against the arguments: only those calls hang, and ignore TERM.
if [ -s /tmp/flags/python_hang ]; then
  # shellcheck disable=SC2254
  case "$*" in $(cat /tmp/flags/python_hang)) exec > /dev/null 2>&1; trap '' TERM; sleep 1000 ;; esac
fi
exec /usr/bin/python3 "$@"
PYWRAPPER
  chmod 0755 /usr/local/bin/python3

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
  normalize_hex "$serial" > "$dir/set_id"
}

stamp() { date -u -d "$1" +%Y%m%d%H%M%SZ; }
normalize_hex() { local hex; hex=$(printf '%s' "$1" | tr 'A-F' 'a-f' | sed 's/^0*//'); printf '%s' "${hex:-0}"; }
iso_not_after() { date -u -d "$(/usr/bin/openssl x509 -in "$1" -noout -enddate | cut -d= -f2)" +%Y-%m-%dT%H:%M:%SZ; }
set_id_of() { cat "$W/$1/set_id"; }

# ---------------------------------------------------------------- helpers

reset() {
  # hung stand-ins that ignore TERM outlive a killed script; they hold no pipe, but are cleared here
  pkill -KILL -x sleep 2> /dev/null
  rm -rf "$STORE" "$FLAGS" "$LIVE" "$STATE" "$METRICS" /tmp/ops.log /tmp/aws.calls /tmp/certbot.calls \
    /tmp/put_count /tmp/delete_count /tmp/literal_value_args /tmp/spaced /tmp/env.log /tmp/put_modes /tmp/certbot.pid
  mkdir -p "$FLAGS" "$STORE"
  default_env
}

default_env() {
  RENV=()
  RENV[CERTIFICATES_HOSTS]=$HOST
  RENV[CERTIFICATES_SSM_PREFIX]=$PREFIX
  RENV[CERTIFICATES_AWS_REGION]=eu-west-1
  RENV[CERTIFICATES_ACME_SERVER]=production
  RENV[CERTIFICATES_ACME_EMAIL]=acme@example.test
  RENV[CERTIFICATES_DNS_API_TOKEN]=$FAKE_TOKEN
  RENV[CERTIFICATES_ALERT_DAYS]=1
  RENV[CERTIFICATES_AWS_TIMEOUT]=5
  RENV[CERTIFICATES_CERTBOT_TIMEOUT]=10
}

use_fixture() { echo "$1" > "$FLAGS/fixture"; }
use_fixture_for() { echo "$2" > "$FLAGS/fixture.$1"; }

# run_renewer: the script with exactly the variables in RENV, under an outer bound.
run_renewer() {
  local pairs=() key
  for key in "${!RENV[@]}"; do pairs+=("$key=${RENV[$key]}"); done
  OUT=$(env -i PATH="$PATH" HOME=/root "${pairs[@]}" timeout 120 bash -c 'echo $$ > "$1"; exec "$2"' _ "$FLAGS/renewer_pid" "$SCRIPT" 2>&1)
  RC=$?
}

run_node() {
  OUT=$($NODE 2>&1)
  RC=$?
}

ops_line() { paste -sd'|' /tmp/ops.log 2> /dev/null | sed 's/|/ | /g'; }
puts() { grep '^PUT ' /tmp/ops.log 2> /dev/null | cut -d' ' -f2; }
deletes() { grep '^DELETE ' /tmp/ops.log 2> /dev/null | cut -d' ' -f2; }
certbot_runs() { grep -c '^CERTBOT ' /tmp/ops.log 2> /dev/null; }
set_ids() { ls "$PBASE/$HOST/sets" 2> /dev/null | tr '\n' ' '; }
pointer() { cat "$PBASE/$HOST/current" 2> /dev/null; }
pointer_version() { cat "$PBASE/$HOST/current.version" 2> /dev/null; }
set_parts() { ls "$PBASE/$HOST/sets/$1" 2> /dev/null | grep -v '\.\(version\|type\)$' | tr '\n' ' '; }
certbot_arg_line() { grep '^ARGV \[certonly\]' /tmp/certbot.calls | head -1; }
register_arg_line() { grep '^ARGV \[register\]' /tmp/certbot.calls | head -1; }
# parameters written that are not the ACME account (the account is written before a certificate is issued)
set_puts() { puts | grep -v '/_acme_account/'; }

# publish <fixture> [rollback]: what an earlier run of the renewer would have left in the store
publish() {
  local sid dir
  sid=$(set_id_of "$1")
  dir=$PBASE/$HOST/sets/$sid
  mkdir -p "$dir"
  cp "$W/$1/cert.pem" "$dir/cert"
  cp "$W/$1/chain.pem" "$dir/chain"
  cp "$W/$1/privkey.pem" "$dir/privkey"
  iso_not_after "$W/$1/cert.pem" > "$dir/not_after"
  printf '{"set_id": "%s", "rollback": %s}' "$sid" "${2:-false}" > "$PBASE/$HOST/current"
  echo $(( $(cat "$PBASE/$HOST/current.version" 2> /dev/null || echo 0) + 1 )) > "$PBASE/$HOST/current.version"
}

expect_nothing_written() { # <description>
  assert_eq "$(set_puts | wc -l | tr -d ' ')" 0 "$1: no set part and no pointer written"
  assert_eq "$(deletes | wc -l | tr -d ' ')" 0 "$1: no parameter deleted"
}

installed_serial() { /usr/bin/openssl x509 -in "$LIVE/cert.pem" -noout -serial | sed 's/serial=//' | tr 'A-F' 'a-f' | sed 's/^0*//'; }

assert_installed() { # <fixture> <description>: the node's files are byte-equal to what certbot produced
  assert_eq "$(sha256sum < "$LIVE/cert.pem")" "$(sha256sum < "$W/$1/cert.pem")" "$2: cert.pem byte-equal"
  assert_eq "$(sha256sum < "$LIVE/chain.pem")" "$(sha256sum < "$W/$1/chain.pem")" "$2: chain.pem byte-equal"
  assert_eq "$(sha256sum < "$LIVE/privkey.pem")" "$(sha256sum < "$W/$1/privkey.pem")" "$2: privkey.pem byte-equal"
  assert_eq "$(sha256sum < "$LIVE/fullchain.pem")" "$(cat "$W/$1/cert.pem" "$W/$1/chain.pem" | sha256sum)" "$2: fullchain.pem is cert + chain"
}

# ---------------------------------------------------------------- cases

case_a_no_pointer_set_first_pointer_last() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  local set=$ROOT/sets/abc1
  assert_eq "$(ops_line)" "REGISTER | PUT $PREFIX/_acme_account/accounts SecureString no-overwrite alias/aws/ssm | CERTBOT $HOST | PUT $set/cert String no-overwrite - | PUT $set/chain String no-overwrite - | PUT $set/privkey SecureString no-overwrite alias/aws/ssm | PUT $set/not_after String no-overwrite - | PUT $ROOT/current String overwrite -" \
    "register, account, certbot, the four parts without overwrite, the pointer last with overwrite"
  assert_eq "$(sha256sum < "$PBASE/$HOST/sets/abc1/cert")" "$(sha256sum < "$W/a/cert.pem")" "cert stored byte-equal"
  assert_eq "$(sha256sum < "$PBASE/$HOST/sets/abc1/chain")" "$(sha256sum < "$W/a/chain.pem")" "chain stored byte-equal"
  assert_eq "$(sha256sum < "$PBASE/$HOST/sets/abc1/privkey")" "$(sha256sum < "$W/a/privkey.pem")" "privkey stored byte-equal"
  assert_eq "$(cat "$PBASE/$HOST/sets/abc1/not_after")" "$(iso_not_after "$W/a/cert.pem")" "not_after is the certificate's end date"
  assert_eq "$(wc -c < "$PBASE/$HOST/sets/abc1/not_after" | tr -d ' ')" 20 "not_after has no trailing newline (the Elixir side parses the stored value as is)"
  assert_eq "$(wc -c < "$PBASE/$HOST/current" | tr -d ' ')" "$(printf '%s' '{"set_id": "abc1", "rollback": false}' | wc -c | tr -d ' ')" "the pointer has no trailing newline either"
  assert_eq "$(pointer)" '{"set_id": "abc1", "rollback": false}' "pointer JSON exactly as the node reads it"
  assert_eq "$(cat "$PBASE/$HOST/sets/abc1/privkey.type")" "SecureString alias/aws/ssm" "the key is a SecureString under the default KMS alias"
  assert_absent /tmp/literal_value_args "every value went in as a file, never on the command line"
}

case_a2_certbot_arguments() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  run_renewer
  local line
  line=$(certbot_arg_line)
  assert_eq "$RC" 0 "exit 0"
  for token in "[certonly]" "[--dns-cloudflare]" "[--dns-cloudflare-credentials]" "[--key-type] [ecdsa]" "[--cert-name] [$HOST]" "[-d] [$HOST]" \
    "[--non-interactive]" "[--agree-tos]" "[--email] [acme@example.test]" \
    "[--server] [https://acme-v02.api.letsencrypt.org/directory]"; do
    assert_contains "$line" "$token" "certbot gets $token"
  done
  assert_not_contains "$line" "--preferred-chain" "no preferred chain unless asked for"
  local register_line
  register_line=$(register_arg_line)
  for token in "[register]" "[--non-interactive]" "[--agree-tos]" "[--email] [acme@example.test]" "[--server] [https://acme-v02.api.letsencrypt.org/directory]"; do
    assert_contains "$register_line" "$token" "register gets $token"
  done
  assert_not_contains "$register_line" "--dns-cloudflare" "register needs no DNS plugin"
  assert_not_contains "$line" "$FAKE_TOKEN" "the token is not in certbot's arguments"
  assert_eq "$(grep '^WORK_DIR_MODE' /tmp/certbot.calls | cut -d' ' -f2)" 700 "the temporary directory is 0700"
  assert_contains "$(grep '^CRED_CONTENT' /tmp/certbot.calls)" "dns_cloudflare_api_token = $FAKE_TOKEN" "the credential file holds the token"
  assert_eq "$(grep '^CRED_MODE' /tmp/certbot.calls | cut -d' ' -f2)" 600 "the credential file is 0600"
  assert_eq "$(grep '^CRED_DIR_MODE' /tmp/certbot.calls | cut -d' ' -f2)" 700 "its directory is 0700"
}

case_a3_staging_is_the_default() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  unset 'RENV[CERTIFICATES_ACME_SERVER]'
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_contains "$(certbot_arg_line)" "[--server] [https://acme-staging-v02.api.letsencrypt.org/directory]" "no acme server given: Let's Encrypt staging"
  assert_eq "$(pointer)" "" "nothing under the production prefix"
  assert_absent "$PBASE" "the production prefix does not exist"
  assert_eq "$(cat "$SBASE/$HOST/current")" '{"set_id": "abc1", "rollback": false}' "the pointer is under the -staging prefix"
}

case_a4_preferred_chain_and_key_type_only_when_set() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  RENV[CERTIFICATES_PREFERRED_CHAIN]="ISRG Root X2"
  RENV[CERTIFICATES_KEY_TYPE]=rsa
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_contains "$(certbot_arg_line)" "[--preferred-chain] [ISRG Root X2]" "the preferred chain is one argument"
  assert_contains "$(certbot_arg_line)" "[--key-type] [rsa]" "the key type is configurable"
}

case_b_enough_days_left_no_certbot() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+31 days"
  publish a
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_absent /tmp/certbot.calls "certbot was not called"
  expect_nothing_written "31 days left"
  assert_contains "$OUT" "$HOST set abc1" "the status pass names the set"
  assert_contains "$OUT" "days left" "and the days left"

  reset
  issue ca1 int1 a abc1 "-1 day" "+29 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  publish a
  use_fixture b
  run_renewer
  assert_eq "$RC" 0 "fewer than 30 days left: renewed, exit 0"
  assert_eq "$(certbot_runs)" 1 "certbot was called once"
  assert_eq "$(pointer)" '{"set_id": "beef2", "rollback": false}' "pointer moved to the new set"
}

case_c_oversized_part_nothing_written_next_host_goes_on() {
  reset
  issue ca1 int1 big abc1 "-1 day" "+60 days"
  issue ca1 int1 ok beef2 "-1 day" "+60 days"
  for _ in 1 2 3 4 5 6 7 8; do cat "$W/ca1/int1.pem" >> "$W/big/chain.pem"; done
  RENV[CERTIFICATES_HOSTS]="$HOST $HOST2"
  use_fixture_for $HOST big
  use_fixture_for $HOST2 ok
  run_renewer
  assert_eq "$RC" 1 "exit 1"
  assert_contains "$OUT" "advanced tier" "says which tier to use"
  assert_contains "$OUT" "chain is" "names the part"
  assert_eq "$(puts | grep -c "/$HOST/")" 0 "nothing written for the oversized host"
  assert_not_contains "$(ops_line)" "PUT $PREFIX/$HOST/" "no put under the oversized host's name"
  assert_absent "$PBASE/$HOST" "no directory for the oversized host in the store"
  assert_eq "$(cat "$PBASE/$HOST2/current")" '{"set_id": "beef2", "rollback": false}' "the next host was published"
  assert_eq "$(certbot_runs)" 2 "both hosts were tried"
}

oversize_case() { # <part> <size> <expected: refused|published>
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  local file=$W/a/$1.pem current
  current=$(wc -c < "$file")
  head -c $(( $2 - current )) /dev/zero | tr '\0' ' ' >> "$file"
  assert_eq "$(wc -c < "$file")" "$2" "$1 is $2 bytes"
  use_fixture a
  run_renewer
  if [ "$3" = refused ]; then
    assert_eq "$RC" 1 "$1 at $2 bytes: exit 1"
    assert_contains "$OUT" "advanced tier" "$1 at $2 bytes: loud"
    expect_nothing_written "$1 at $2 bytes"
  else
    assert_eq "$RC" 0 "$1 at $2 bytes: exit 0"
    assert_eq "$(pointer)" '{"set_id": "abc1", "rollback": false}' "$1 at $2 bytes: published"
  fi
}

case_c2_limit_is_4096_bytes_inclusive() {
  oversize_case chain 4096 published
  oversize_case chain 4097 refused
}

case_c3_cert_and_key_sizes_are_guarded_too() {
  oversize_case cert 4097 refused
  oversize_case privkey 4097 refused
}

case_d_certbot_fails_nothing_written_and_temp_removed() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  touch $FLAGS/certbot_fail
  run_renewer
  assert_eq "$RC" 1 "exit 1"
  expect_nothing_written "certbot failed"
  assert_eq "$(certbot_runs)" 1 "certbot was called"
  local config cred work
  config=$(grep '^CONFIG_DIR' /tmp/certbot.calls | tail -1 | cut -d' ' -f2-)
  cred=$(grep '^CRED ' /tmp/certbot.calls | cut -d' ' -f2-)
  work=$(dirname "$(dirname "$config")")
  assert_absent "$cred" "the credential file is gone"
  assert_absent "$config" "the config directory is gone"
  assert_absent "$work" "the whole temporary directory is gone (the trap)"
  assert_contains "$OUT" "certbot failed" "the failure is named"
  assert_not_contains "$OUT" "$FAKE_TOKEN" "certbot's own output is filtered: no token"
  assert_not_contains "$OUT" "PRIVATE KEY" "certbot's own output is filtered: no key line"
}

case_e_retention_keeps_current_and_previous() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+21 days"
  issue ca1 int1 c c0de3 "-1 day" "+22 days"
  issue ca1 int1 d d00d4 "-1 day" "+90 days"
  use_fixture a; run_renewer; assert_eq "$RC" 0 "run 1"
  assert_eq "$(set_ids)" "abc1 " "after run 1: one set"
  use_fixture b; run_renewer; assert_eq "$RC" 0 "run 2"
  assert_eq "$(set_ids)" "abc1 beef2 " "after run 2: both sets"
  use_fixture c; run_renewer; assert_eq "$RC" 0 "run 3"
  assert_eq "$(set_ids)" "beef2 c0de3 " "after run 3: current and previous only"
  assert_eq "$(deletes | tr '\n' ' ')" "$ROOT/sets/abc1/cert $ROOT/sets/abc1/chain $ROOT/sets/abc1/privkey $ROOT/sets/abc1/not_after " \
    "the oldest set went, not_after last so a half-deleted set still ranks as the old set it is"
  use_fixture d; run_renewer; assert_eq "$RC" 0 "run 4"
  assert_eq "$(set_ids)" "c0de3 d00d4 " "after run 4: current and previous only"
  assert_eq "$(pointer)" '{"set_id": "d00d4", "rollback": false}' "pointer on the newest"
}

case_e2_retention_never_deletes_the_set_current_names_after_a_rollback() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+21 days"
  issue ca1 int1 c c0de3 "-1 day" "+90 days"
  use_fixture a; run_renewer
  use_fixture b; run_renewer
  assert_eq "$(set_ids)" "abc1 beef2 " "two sets before the third run"
  # An operator rolls back to the first set right after the renewer moved the pointer.
  cat > $FLAGS/after_current_put_hook <<HOOK
printf '{"set_id": "abc1", "rollback": true}' > $PBASE/$HOST/current
HOOK
  use_fixture c; run_renewer
  assert_eq "$RC" 0 "run 3 exit 0"
  assert_eq "$(pointer)" '{"set_id": "abc1", "rollback": true}' "current still names the set rolled back to"
  assert_eq "$(set_parts abc1)" "cert chain not_after privkey " "the set current names is whole"
  assert_eq "$(set_parts c0de3)" "cert chain not_after privkey " "the set rollback would choose (newest other set) is whole"
  assert_eq "$(set_ids)" "abc1 c0de3 " "only the set that is neither was deleted"
}

case_f_no_secret_in_output_or_arguments() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  local key_marker
  key_marker=$(sed -n 2p "$W/a/privkey.pem" | cut -c1-24)
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_ne "$key_marker" "" "the key-shaped marker is a real line of the key"
  assert_not_contains "$OUT" "$key_marker" "success: key text not in the output"
  assert_not_contains "$OUT" "$FAKE_TOKEN" "success: token not in the output"
  assert_not_contains "$OUT" "ACCOUNT_KEY_MARKER" "success: account key not in the output"
  assert_not_contains "$(cat /tmp/aws.calls)" "$key_marker" "key text not in any aws argument"
  assert_not_contains "$(cat /tmp/aws.calls)" "$FAKE_TOKEN" "token not in any aws argument"
  assert_not_contains "$(grep '^ARGV' /tmp/certbot.calls)" "$FAKE_TOKEN" "token not in certbot's argument list"
  assert_absent /tmp/literal_value_args "no value on a command line"

  reset
  issue ca1 int1 b beef2 "-1 day" "+60 days"
  # a failing run with a key that is also printable: key text stays out of every stream
  use_fixture b
  touch $FLAGS/certbot_fail
  run_renewer
  assert_eq "$RC" 1 "failing run exit 1"
  assert_not_contains "$OUT" "$FAKE_TOKEN" "failure: token not in the output"
  assert_not_contains "$OUT" "PRIVATE KEY" "failure: no key line in the output"
}

case_f2_no_trace_of_commands() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  run_renewer
  assert_not_contains "$OUT" "
+ " "no xtrace line in the output"
  assert_eq "$(grep -c 'set -x\|set -o xtrace\|xtrace' $SCRIPT)" 0 "the script never turns tracing on"
}

case_g_staging_and_production_prefixes_are_separate() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  RENV[CERTIFICATES_ACME_SERVER]=staging
  run_renewer
  assert_eq "$RC" 0 "staging run exit 0"
  assert_contains "$(certbot_arg_line)" "acme-staging-v02" "staging server"
  assert_eq "$(puts | grep -vc "^$PREFIX-staging/")" 0 "every parameter is under the -staging prefix"
  assert_absent "$PBASE" "nothing under the production prefix"
  assert_present "$SBASE/_acme_account/accounts" "the account is kept per prefix too"

  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  RENV[CERTIFICATES_ACME_SERVER]=production
  run_renewer
  assert_eq "$RC" 0 "production run exit 0"
  assert_contains "$(certbot_arg_line)" "[--server] [https://acme-v02.api.letsencrypt.org/directory]" "production server"
  assert_eq "$(puts | grep -c "staging")" 0 "no staging name written"
  assert_absent "$SBASE" "nothing under the staging prefix"
}

case_h_account_is_stored_once_and_restored() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  use_fixture a; run_renewer
  assert_eq "$RC" 0 "first run exit 0"
  assert_contains "$(cat /tmp/certbot.calls)" "ACCOUNT registered" "first run: certbot registered an account"
  assert_eq "$(cat "$PBASE/_acme_account/accounts.type")" "SecureString alias/aws/ssm" "stored as a SecureString"
  local registered
  registered=$(grep '^ACCOUNT registered' /tmp/certbot.calls | awk '{print $3}')
  rm -f /tmp/ops.log
  use_fixture b; run_renewer
  assert_eq "$RC" 0 "second run exit 0"
  assert_eq "$(grep -c '^ACCOUNT registered' /tmp/certbot.calls)" 1 "only the first run registered an account"
  assert_eq "$(grep '^ACCOUNT' /tmp/certbot.calls | tail -1)" "ACCOUNT restored $registered" "second run: the same account key came back"
  assert_eq "$(puts | grep -c "_acme_account")" 0 "second run: the account is not written again"
}

case_h2_a_failing_account_write_stops_before_a_certificate_is_issued() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  echo 1 > $FLAGS/fail_put
  run_renewer
  assert_eq "$RC" 1 "account write fails: exit 1"
  assert_contains "$OUT" "could not write $PREFIX/_acme_account/accounts" "names the parameter"
  assert_eq "$(certbot_runs)" 0 "no certificate was issued to be thrown away"
  assert_eq "$(puts | wc -l | tr -d ' ')" 0 "and nothing was written"
}

bad_fixture_case() { # <description> <substring> <function that damages $W/bad>
  reset
  issue ca1 int1 good abc1 "-1 day" "+60 days"
  issue ca1 int1 other beef2 "-1 day" "+60 days"
  issue ca2 int1 foreign 7777 "-1 day" "+60 days"
  rm -rf "$W/bad"
  cp -r "$W/good" "$W/bad"
  "$3"
  use_fixture bad
  run_renewer
  assert_eq "$RC" 1 "$1: exit 1"
  assert_contains "$OUT" "$2" "$1: reason named"
  expect_nothing_written "$1"
  assert_absent "$PBASE/$HOST" "$1: nothing under the host"
  assert_not_contains "$OUT" "$(sed -n 2p "$W/good/privkey.pem" | cut -c1-24)" "$1: no key text printed"
}

damage_chain_with_key() { cat "$W/bad/privkey.pem" >> "$W/bad/chain.pem"; }
damage_chain_with_other_block() { printf -- '-----BEGIN TRUSTED CERTIFICATE-----\nAAAA\n-----END TRUSTED CERTIFICATE-----\n' >> "$W/bad/chain.pem"; }
damage_chain_with_text() { printf 'stray text\n' >> "$W/bad/chain.pem"; }
damage_chain_with_garbage_block() { printf -- '-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n' >> "$W/bad/chain.pem"; }
damage_cert_with_second_block() { cat "$W/bad/chain.pem" >> "$W/bad/cert.pem"; }
damage_key_of_another_set() { cp "$W/other/privkey.pem" "$W/bad/privkey.pem"; }
damage_chain_of_another_ca() { cp "$W/foreign/chain.pem" "$W/bad/chain.pem"; }
damage_cert_expired() { issue ca1 int1 bad 8888 "-40 days" "-2 days"; }

case_j_extra_block_in_chain_refused() { bad_fixture_case "private key block in chain" "chain is not made of certificate blocks only" damage_chain_with_key; }
case_j2_other_block_type_in_chain_refused() { bad_fixture_case "other block type in chain" "chain is not made of certificate blocks only" damage_chain_with_other_block; }
case_j3_text_outside_blocks_refused() { bad_fixture_case "text outside the blocks" "chain is not made of certificate blocks only" damage_chain_with_text; }
case_j4_block_that_is_not_a_certificate_refused() { bad_fixture_case "garbage certificate block" "chain is not made of certificate blocks only" damage_chain_with_garbage_block; }
case_j5_second_block_in_cert_refused() { bad_fixture_case "two blocks in cert" "cert is not made of certificate blocks only" damage_cert_with_second_block; }
case_j6_key_of_another_set_refused() { bad_fixture_case "key of another set" "private key does not match" damage_key_of_another_set; }
case_j7_chain_of_another_ca_refused() { bad_fixture_case "chain of another CA" "chain does not validate" damage_chain_of_another_ca; }
case_j8_expired_certificate_refused() { bad_fixture_case "expired certificate" "certificate has expired, nothing written" damage_cert_expired; }
damage_chain_without_a_block() { printf '\n' > "$W/bad/chain.pem"; }
case_j9_chain_without_any_block_refused() { bad_fixture_case "chain without a block" "chain is not made of certificate blocks only" damage_chain_without_a_block; }

case_k_set_id_and_not_after_formats() {
  reset
  issue ca1 int1 a 0ABC "-1 day" "+60 days"
  assert_eq "$(/usr/bin/openssl x509 -in "$W/a/cert.pem" -noout -serial)" "serial=0ABC" "(control) openssl prints the serial uppercase with a leading zero"
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_eq "$(pointer)" '{"set_id": "abc", "rollback": false}' "pointer set_id is lowercase without leading zeros"
  assert_eq "$(set_ids)" "abc " "the set directory is the same string"
  local not_after
  not_after=$(cat "$PBASE/$HOST/sets/abc/not_after")
  case "$not_after" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) ok "not_after is ISO 8601 with an offset: $not_after" ;;
    *) bad "not_after format: $not_after" ;;
  esac
  assert_eq "$not_after" "$(iso_not_after "$W/a/cert.pem")" "and it is the certificate's date, not a clock"
}

case_l_ssm_unreachable_is_a_failure_not_a_first_run() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  touch $FLAGS/aws_down
  run_renewer
  assert_eq "$RC" 1 "exit 1"
  assert_absent /tmp/certbot.calls "certbot was not called (no certificate wasted on an unreachable store)"
  assert_contains "$OUT" "could not read" "says what failed"
}

case_l2_pointer_naming_a_missing_set_renews() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  mkdir -p "$PBASE/$HOST"
  printf '{"set_id": "ffff", "rollback": false}' > "$PBASE/$HOST/current"
  echo 1 > "$PBASE/$HOST/current.version"
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_eq "$(pointer)" '{"set_id": "abc1", "rollback": false}' "a whole set replaces the dangling pointer"
}

case_n_every_external_call_is_bounded() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  local start

  touch $FLAGS/aws_hang_ignore_term
  RENV[CERTIFICATES_AWS_TIMEOUT]=2
  start=$SECONDS
  run_renewer
  rm -f $FLAGS/aws_hang_ignore_term
  if [ $((SECONDS - start)) -lt 40 ]; then ok "aws that ignores TERM: bounded ($((SECONDS - start))s)"; else bad "aws hang took $((SECONDS - start))s"; fi
  assert_eq "$RC" 1 "aws hang: exit 1"

  reset
  use_fixture a
  touch $FLAGS/certbot_hang
  RENV[CERTIFICATES_CERTBOT_TIMEOUT]=2
  start=$SECONDS
  run_renewer
  rm -f $FLAGS/certbot_hang
  if [ $((SECONDS - start)) -lt 40 ]; then ok "certbot that ignores TERM: bounded ($((SECONDS - start))s)"; else bad "certbot hang took $((SECONDS - start))s"; fi
  assert_eq "$RC" 1 "certbot hang: exit 1"
  expect_nothing_written "certbot hang"

  local pattern
  for pattern in "x509 -noout" "*-serial*" "*-pubkey*" "pkey *" "*-enddate*" "verify *"; do
    reset
    use_fixture a
    printf '%s' "$pattern" > $FLAGS/openssl_hang
    start=$SECONDS
    run_renewer
    rm -f $FLAGS/openssl_hang
    # The python wrapper around the block check has its own bound of 30 s; the inner openssl call
    # must end well before it.
    if [ $((SECONDS - start)) -lt 20 ]; then ok "openssl '$pattern' that ignores TERM: bounded ($((SECONDS - start))s)"; else bad "openssl '$pattern' hang took $((SECONDS - start))s"; fi
    assert_eq "$RC" 1 "openssl '$pattern' hang: exit 1"
    expect_nothing_written "openssl '$pattern' hang"
  done

  # python3: the block check (no pointer yet) and the pointer parser (a published pointer)
  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  use_fixture b
  printf '%s' '*subprocess*' > $FLAGS/python_hang
  start=$SECONDS
  run_renewer
  rm -f $FLAGS/python_hang
  if [ $((SECONDS - start)) -lt 60 ]; then ok "python3 block check that ignores TERM: bounded ($((SECONDS - start))s)"; else bad "python3 block check hang took $((SECONDS - start))s"; fi
  assert_eq "$RC" 1 "python3 block check hang: exit 1"
  expect_nothing_written "python3 block check hang"

  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  publish a
  use_fixture b
  printf '%s' '*fullmatch*' > $FLAGS/python_hang
  start=$SECONDS
  run_renewer
  rm -f $FLAGS/python_hang
  if [ $((SECONDS - start)) -lt 60 ]; then ok "python3 pointer parser that ignores TERM: bounded ($((SECONDS - start))s)"; else bad "python3 pointer parser hang took $((SECONDS - start))s"; fi
  assert_eq "$RC" 1 "python3 pointer parser hang: exit 1"
}

case_p_required_inputs() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  local name
  for name in CERTIFICATES_ACME_EMAIL CERTIFICATES_DNS_API_TOKEN CERTIFICATES_HOSTS CERTIFICATES_SSM_PREFIX CERTIFICATES_AWS_REGION; do
    reset
    use_fixture a
    unset "RENV[$name]"
    run_renewer
    assert_eq "$RC" 2 "$name missing: exit 2"
    assert_contains "$OUT" "$name is required" "$name missing: named"
    assert_absent /tmp/certbot.calls "$name missing: certbot not called"
  done
  reset
  RENV[CERTIFICATES_ACME_SERVER]=prod
  run_renewer
  assert_eq "$RC" 2 "unknown acme server: exit 2"
  reset
  RENV[CERTIFICATES_KEY_TYPE]=dsa
  run_renewer
  assert_eq "$RC" 2 "unknown key type: exit 2"
  reset
  RENV[CERTIFICATES_SSM_PREFIX]=no-leading-slash
  run_renewer
  assert_eq "$RC" 2 "prefix without a leading slash: exit 2"
  assert_eq "$(grep -cE '[A-Za-z0-9._-]+@[A-Za-z0-9-]+\.[A-Za-z]+' "$SCRIPT")" 0 "the script carries no e-mail address, so no default"
}

case_q_status_pass_alerts() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+10 days"
  publish a
  use_fixture a
  RENV[CERTIFICATES_RENEW_DAYS]=5
  RENV[CERTIFICATES_ALERT_DAYS]=21
  run_renewer
  assert_eq "$RC" 1 "10 days left, alert at 21: exit 1"
  assert_contains "$OUT" "ALERT" "the host is flagged"
  assert_absent /tmp/certbot.calls "not renewed (threshold is 5)"

  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  touch $FLAGS/certbot_fail
  run_renewer
  assert_eq "$RC" 1 "no pointer and certbot failing: exit 1"
  assert_contains "$OUT" "$HOST: not set" "the status pass says not set, never 0 days"
}

case_r_signal_runs_the_trap_and_spaces_in_tmpdir() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  mkdir -p "/tmp/spaced/with space"
  RENV[TMPDIR]="/tmp/spaced/with space"
  RENV[CERTIFICATES_CERTBOT_TIMEOUT]=4
  touch $FLAGS/certbot_hang
  local pairs=() key
  for key in "${!RENV[@]}"; do pairs+=("$key=${RENV[$key]}"); done
  env -i PATH="$PATH" HOME=/root "${pairs[@]}" bash -c 'echo $$ > "$1"; exec "$2"' _ "$FLAGS/renewer_pid" "$SCRIPT" > /tmp/spaced/out 2>&1 &
  wait_for_op '^CERTBOT'
  assert_present "$(grep '^CONFIG_DIR' /tmp/certbot.calls | tail -1 | cut -d' ' -f2-)" "the temporary directory exists while certbot runs"
  kill -TERM "$(cat $FLAGS/renewer_pid)"
  wait $!
  RC=$?
  rm -f $FLAGS/certbot_hang
  assert_eq "$RC" 143 "TERM: exit 143"
  assert_eq "$(ls -A "/tmp/spaced/with space" | wc -l | tr -d ' ')" 0 "nothing left in a TMPDIR with a space in its name"

  reset
  mkdir -p "/tmp/spaced/with space"
  RENV[TMPDIR]="/tmp/spaced/with space"
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "success with a space in TMPDIR: exit 0"
  assert_eq "$(ls -A "/tmp/spaced/with space" | wc -l | tr -d ' ')" 0 "nothing left after a success either"
}

# start_renewer_in_background: the script as a background job; its pid is in flags/renewer_pid
start_renewer_in_background() {
  local pairs=() key
  for key in "${!RENV[@]}"; do pairs+=("$key=${RENV[$key]}"); done
  env -i PATH="$PATH" HOME=/root "${pairs[@]}" bash -c 'echo $$ > "$1"; exec "$2"' _ "$FLAGS/renewer_pid" "$SCRIPT" > /tmp/spaced/out 2>&1 &
  RENEWER_BG=$!
}

wait_for_op() { # <extended regex matched against /tmp/ops.log>
  local waited=0
  until grep -qE "$1" /tmp/ops.log 2> /dev/null || [ "$waited" -gt 100 ]; do sleep 0.1; waited=$((waited + 1)); done
}

wait_for_file() { # <file>
  local waited=0
  until [ -s "$1" ] || [ "$waited" -gt 100 ]; do sleep 0.1; waited=$((waited + 1)); done
}

case_s_term_to_the_script_alone_ends_it_promptly() {
  local start elapsed pid
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  mkdir -p /tmp/spaced
  RENV[CERTIFICATES_CERTBOT_TIMEOUT]=60
  touch $FLAGS/certbot_hang
  start_renewer_in_background
  wait_for_op '^CERTBOT'
  sleep 0.5
  pid=$(cat /tmp/certbot.pid)
  start=$SECONDS
  kill -TERM "$(cat $FLAGS/renewer_pid)"
  wait $RENEWER_BG
  RC=$?
  elapsed=$((SECONDS - start))
  rm -f $FLAGS/certbot_hang
  if [ "$elapsed" -lt 10 ]; then ok "certbot running: TERM to the script alone ended it in ${elapsed}s"; else bad "TERM took ${elapsed}s with a 60 s certbot bound"; fi
  assert_eq "$RC" 143 "exit 143"
  if kill -0 "$pid" 2> /dev/null; then bad "certbot (pid $pid) is still alive"; else ok "certbot was stopped with it"; fi
  assert_absent "$(grep '^CONFIG_DIR' /tmp/certbot.calls | tail -1 | cut -d' ' -f2- | xargs dirname | xargs dirname)" "the temporary directory is gone"
  expect_nothing_written "terminated"

  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  RENV[CERTIFICATES_AWS_TIMEOUT]=60
  touch $FLAGS/aws_hang_ignore_term
  mkdir -p /tmp/spaced
  start_renewer_in_background
  wait_for_file /tmp/aws.calls
  sleep 0.5
  start=$SECONDS
  kill -TERM "$(cat $FLAGS/renewer_pid)"
  wait $RENEWER_BG
  RC=$?
  elapsed=$((SECONDS - start))
  rm -f $FLAGS/aws_hang_ignore_term
  if [ "$elapsed" -lt 10 ]; then ok "aws running: TERM to the script alone ended it in ${elapsed}s"; else bad "TERM took ${elapsed}s with a 60 s aws bound"; fi
  assert_eq "$RC" 143 "exit 143"
}

case_t_certbot_never_sees_aws_credentials_or_the_token() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  RENV[AWS_ACCESS_KEY_ID]=fake-access-key
  RENV[AWS_SECRET_ACCESS_KEY]=fake-secret-key
  RENV[AWS_SESSION_TOKEN]=fake-session-token
  RENV[AWS_REGION]=eu-west-1
  RENV[AWS_PROFILE]=fake-profile
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_eq "$(grep -c '^certbot ' /tmp/env.log)" 2 "certbot ran twice (register, certonly)"
  assert_eq "$(grep '^certbot ' /tmp/env.log | grep -c ' AWS_')" 0 "no AWS_ variable in certbot's environment"
  assert_eq "$(grep '^aws ' /tmp/env.log | grep -vc 'AWS_ACCESS_KEY_ID.*AWS_SECRET_ACCESS_KEY.*AWS_SESSION_TOKEN\|AWS_ACCESS_KEY_ID.*AWS_PROFILE')" 0 "(control) aws still gets its credentials"
  assert_eq "$(grep -c 'CERTIFICATES_DNS_API_TOKEN' /tmp/env.log)" 0 "the DNS token is in no child's environment, certbot's or aws's"
  assert_ne "$(wc -l < /tmp/env.log | tr -d ' ')" 0 "(control) the environment log has entries"
}

case_u_oversized_account_is_found_before_a_certificate_is_issued() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  touch $FLAGS/account_big
  run_renewer
  assert_eq "$RC" 1 "exit 1"
  assert_contains "$OUT" "ACME account is over 4096 bytes" "loud"
  assert_contains "$OUT" "advanced tier" "says what to do"
  assert_eq "$(grep -c '^REGISTER' /tmp/ops.log)" 1 "the account was registered first"
  assert_eq "$(certbot_runs)" 0 "certonly was never called: no certificate issued to be thrown away"
  assert_eq "$(puts | wc -l | tr -d ' ')" 0 "nothing written"
  assert_not_contains "$OUT" "ACCOUNT_KEY_MARKER" "the account key is not printed"
}

case_v_modes_come_from_the_umask() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+60 days"
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_eq "$(grep -c . /tmp/put_modes)" 6 "six files were given to aws (account, four parts, pointer)"
  assert_eq "$(grep -vc '^600 ' /tmp/put_modes)" 0 "every one is 0600, also the key copied from a 0644 source"
  assert_eq "$(grep '^CRED_MODE' /tmp/certbot.calls | cut -d' ' -f2)" 600 "credential file 0600"
  assert_eq "$(grep '^CRED_DIR_MODE' /tmp/certbot.calls | cut -d' ' -f2)" 700 "its directory 0700"
  assert_eq "$(grep '^WORK_DIR_MODE' /tmp/certbot.calls | cut -d' ' -f2)" 700 "the temporary directory 0700"
}

case_y_retention_keeps_a_set_with_an_unreadable_not_after() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+21 days"
  issue ca1 int1 c c0de3 "-1 day" "+90 days"
  use_fixture a; run_renewer
  use_fixture b; run_renewer
  local sets=$PBASE/$HOST/sets part
  for part in cert chain privkey; do
    mkdir -p "$sets/dead1" "$sets/dead2"
    cp "$W/a/$part.pem" "$sets/dead1/$part"
    cp "$W/a/$part.pem" "$sets/dead2/$part"
  done
  printf '%s' 'SECRETMARKER9f3a' > "$sets/dead1/not_after"
  use_fixture c; run_renewer
  assert_eq "$RC" 0 "exit 0"
  assert_eq "$(set_ids)" "beef2 c0de3 dead1 " "unreadable dead1 kept, the readable old set abc1 and the incomplete dead2 (no not_after, never pointed at) deleted"
  assert_contains "$OUT" "WARNING: $HOST: set dead1 has an unreadable not_after, kept" "warns, naming the set"
  assert_not_contains "$OUT" "SECRETMARKER9f3a" "never the value"
  assert_eq "$(set_parts dead1)" "cert chain not_after privkey " "kept whole"
  assert_eq "$(pointer)" '{"set_id": "c0de3", "rollback": false}' "pointer on the newest"
}

# --- a run killed or failing between any two writes leaves the pointer on the last whole set

prepare_a_node_on_the_first_set() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  issue ca1 int1 c c0de3 "-1 day" "+90 days"
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "first run exit 0"
  run_node
  assert_eq "$RC" 0 "the node installs the first set"
  rm -f /tmp/ops.log /tmp/put_count /tmp/delete_count
  POINTER_BEFORE=$(pointer)
  VERSION_BEFORE=$(pointer_version)
}

kill_row() { # <label> <expected parts of the new set> <expected pointer: same|moved>
  assert_ne "$RC" 0 "$1: the script did not finish"
  if [ "$3" = same ]; then
    assert_eq "$(pointer)" "$POINTER_BEFORE" "$1: pointer unchanged"
    assert_eq "$(pointer_version)" "$VERSION_BEFORE" "$1: pointer Version unchanged"
  else
    assert_eq "$(pointer)" '{"set_id": "beef2", "rollback": false}' "$1: pointer on the new, whole set"
  fi
  assert_eq "$(set_parts beef2)" "$2" "$1: parts of the new set"
  echo "info: $1 -> pointer $(pointer) version $(pointer_version); new set has: ${2:-nothing}"
}

case_m_kill_between_every_two_writes_before_the_pointer() {
  local n parts expected
  expected=("" "cert " "cert chain " "cert chain privkey " "cert chain not_after privkey ")
  for n in 1 2 3 4 5; do
    prepare_a_node_on_the_first_set
    use_fixture b
    echo "$n" > $FLAGS/kill_before_put
    run_renewer
    rm -f $FLAGS/kill_before_put
    kill_row "killed before write $n of 5" "${expected[$((n - 1))]}" same
    run_node
    assert_eq "$RC" 0 "killed before write $n: the node still works"
    assert_eq "$(installed_serial)" abc1 "killed before write $n: and still serves the last whole set"
  done
}

case_m2_kill_after_the_pointer_before_retention() {
  prepare_a_node_on_the_first_set
  use_fixture b
  echo 5 > $FLAGS/kill_after_put
  run_renewer
  kill_row "killed after the pointer write" "cert chain not_after privkey " moved
  assert_eq "$(set_ids)" "abc1 beef2 " "both sets still there"
  run_node
  assert_eq "$(installed_serial)" beef2 "the node installs the new set"
}

case_m3_a_failing_write_never_moves_the_pointer() {
  local n
  for n in 1 2 3 4 5; do
    prepare_a_node_on_the_first_set
    use_fixture b
    echo "$n" > $FLAGS/fail_put
    run_renewer
    rm -f $FLAGS/fail_put
    assert_eq "$RC" 1 "write $n of 5 fails: exit 1"
    assert_contains "$OUT" "could not write" "write $n fails: loud"
    assert_eq "$(pointer)" "$POINTER_BEFORE" "write $n fails: pointer unchanged"
    assert_eq "$(pointer_version)" "$VERSION_BEFORE" "write $n fails: pointer Version unchanged"
  done
}

case_m4_kill_between_the_deletes_of_retention() {
  local n
  for n in 1 2 3 4; do
    reset
    issue ca1 int1 a abc1 "-1 day" "+20 days"
    issue ca1 int1 b beef2 "-1 day" "+21 days"
    issue ca1 int1 c c0de3 "-1 day" "+90 days"
    use_fixture a; run_renewer
    use_fixture b; run_renewer
    rm -f /tmp/put_count /tmp/delete_count
    use_fixture c
    echo "$n" > $FLAGS/kill_before_delete
    run_renewer
    rm -f $FLAGS/kill_before_delete
    assert_ne "$RC" 0 "killed before delete $n of 4: the script did not finish"
    assert_eq "$(pointer)" '{"set_id": "c0de3", "rollback": false}' "killed before delete $n: pointer on the new set"
    assert_eq "$(set_parts c0de3)" "cert chain not_after privkey " "killed before delete $n: new set whole"
    assert_eq "$(set_parts beef2)" "cert chain not_after privkey " "killed before delete $n: previous set whole"
    echo "info: killed before delete $n -> oldest set has: $(set_parts abc1)"
  done
}

# --- end to end with the node script from the node side of this library

case_i_part1_renew_twice_and_install() {
  reset
  issue ca1 int1 a abc1 "-1 day" "+20 days"
  issue ca1 int1 b beef2 "-1 day" "+90 days"
  issue ca1 int1 c c0de3 "-1 day" "+90 days"
  use_fixture a
  run_renewer
  assert_eq "$RC" 0 "renewal 1: exit 0"
  run_node
  assert_eq "$RC" 0 "node installs set 1: exit 0"
  assert_contains "$OUT" "shared certificate installed: $HOST set abc1" "node says it installed set abc1"
  assert_installed a "set 1"
  assert_eq "$(stat -c %a "$LIVE/privkey.pem")" 600 "set 1: key is 0600"
  use_fixture b
  run_renewer
  assert_eq "$RC" 0 "renewal 2: exit 0"
  run_node
  assert_eq "$RC" 0 "node installs set 2: exit 0"
  assert_contains "$OUT" "shared certificate installed: $HOST set beef2" "node says it installed set beef2"
  assert_installed b "set 2"
  assert_eq "$(set_ids)" "abc1 beef2 " "both sets in the store before the rollback"
}

# input of part 2: /opt/rollback_pointer, the pointer value the real rollback task wrote
case_i_part2_after_rollback_install_previous_then_renew() {
  default_env
  assert_eq "$(cat /opt/rollback_pointer)" '{"rollback":true,"set_id":"abc1"}' "the real rollback task pointed at set 1 with the marker"
  mkdir -p "$PBASE/$HOST"
  cp /opt/rollback_pointer "$PBASE/$HOST/current"
  echo $(( $(pointer_version) + 1 )) > "$PBASE/$HOST/current.version"
  run_node
  assert_eq "$RC" 0 "node installs the previous set after the rollback: exit 0"
  assert_installed a "after rollback"
  use_fixture c
  run_renewer
  assert_eq "$RC" 0 "renewal 3 (the rolled-back set is due): exit 0"
  assert_eq "$(pointer)" '{"set_id": "c0de3", "rollback": false}' "pointer on set 3"
  assert_eq "$(set_ids)" "beef2 c0de3 " "retention kept current and the set rollback would choose"
  run_node
  assert_eq "$RC" 0 "node installs set 3: exit 0"
  assert_installed c "set 3"
}

# ---------------------------------------------------------------- main

case_name=${1:-}
if [ "$case_name" = setup ]; then
  setup
  exit 0
fi
"case_$case_name"
[ "$FAILS" -eq 0 ]
