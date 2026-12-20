#!/usr/bin/env bash
# Issues one Let's Encrypt certificate per host name with certbot (DNS challenge through
# Cloudflare) and publishes it into AWS SSM Parameter Store as a whole SET:
#
#   <prefix>/<host>/sets/<set_id>/cert, chain, privkey (SecureString), not_after
#   <prefix>/<host>/current = {"set_id": "<set_id>", "rollback": false}
#
# The four parts are written first, never overwriting, and the pointer last, so a run
# that stops anywhere leaves `current` on the last whole set. Everything a node checks
# before it installs a set is checked here before anything is written, so a set that
# every node would refuse is never published. See guides/how-to/shared_certificate_renewer.md.
#
# Inputs (environment):
#   CERTIFICATES_HOSTS             host names, separated by spaces or commas (required)
#   CERTIFICATES_SSM_PREFIX        SSM path prefix, starts with / (required)
#   CERTIFICATES_AWS_REGION        (required)
#   CERTIFICATES_ACME_EMAIL        ACME account e-mail (required, no default)
#   CERTIFICATES_DNS_API_TOKEN     Cloudflare API token (required, secret)
#   CERTIFICATES_ACME_SERVER       staging (default) or production; staging writes under <prefix>-staging
#   CERTIFICATES_RENEW_DAYS        renew when fewer days are left (default 30)
#   CERTIFICATES_ALERT_DAYS        exit 1 when fewer days are left after the run (default 21)
#   CERTIFICATES_KEY_TYPE          ecdsa (default) or rsa
#   CERTIFICATES_KMS_KEY_ID        key for the SecureString (default alias/aws/ssm)
#   CERTIFICATES_PREFERRED_CHAIN   passed to certbot --preferred-chain; off by default
#   CERTIFICATES_AWS_TIMEOUT       seconds per aws call (default 30)
#   CERTIFICATES_CERTBOT_TIMEOUT   seconds for one certbot run (default 900)
#
# Needs bash 4.4 or newer (stock macOS bash 3.2 cannot run it), GNU coreutils (date -d, timeout, shred),
# procps (pgrep), openssl, python3, tar, base64, aws, certbot.
# certbot runs without any AWS_* variable and without the DNS token in its environment's reach other
# than the 0600 file it is given; aws never sees the token.
# Never prints the token, a key or the account; never sets a shell trace.
set -u
# The one mechanism that makes every file and directory below private (tests pin the modes).
umask 077

MAX_PART_BYTES=4096

die_input() {
  echo "ERROR: $1" >&2
  exit 2
}

require_input() { # <name> <value>
  [ -n "$2" ] || die_input "$1 is required"
}

HOSTS=${CERTIFICATES_HOSTS:-}
SSM_PREFIX=${CERTIFICATES_SSM_PREFIX:-}
REGION=${CERTIFICATES_AWS_REGION:-}
ACME_EMAIL=${CERTIFICATES_ACME_EMAIL:-}
DNS_TOKEN=${CERTIFICATES_DNS_API_TOKEN:-}
ACME_SERVER=${CERTIFICATES_ACME_SERVER:-staging}
RENEW_DAYS=${CERTIFICATES_RENEW_DAYS:-30}
ALERT_DAYS=${CERTIFICATES_ALERT_DAYS:-21}
KEY_TYPE=${CERTIFICATES_KEY_TYPE:-ecdsa}
KMS_KEY=${CERTIFICATES_KMS_KEY_ID:-alias/aws/ssm}
PREFERRED_CHAIN=${CERTIFICATES_PREFERRED_CHAIN:-}
AWS_TIMEOUT=${CERTIFICATES_AWS_TIMEOUT:-30}
CERTBOT_TIMEOUT=${CERTIFICATES_CERTBOT_TIMEOUT:-900}
# The token stays in a shell variable only: children (aws, certbot) never inherit it.
unset CERTIFICATES_DNS_API_TOKEN

require_input CERTIFICATES_HOSTS "$HOSTS"
require_input CERTIFICATES_SSM_PREFIX "$SSM_PREFIX"
require_input CERTIFICATES_AWS_REGION "$REGION"
require_input CERTIFICATES_ACME_EMAIL "$ACME_EMAIL"
require_input CERTIFICATES_DNS_API_TOKEN "$DNS_TOKEN"
[[ "${SSM_PREFIX}" == /* ]] || die_input "CERTIFICATES_SSM_PREFIX must start with /"
[[ "${RENEW_DAYS}" =~ ^[0-9]+$ ]] || die_input "CERTIFICATES_RENEW_DAYS must be a number"
[[ "${ALERT_DAYS}" =~ ^[0-9]+$ ]] || die_input "CERTIFICATES_ALERT_DAYS must be a number"

case "${KEY_TYPE}" in
  ecdsa | rsa) ;;
  *) die_input "CERTIFICATES_KEY_TYPE must be ecdsa or rsa" ;;
esac

SSM_PREFIX=${SSM_PREFIX%/}
case "${ACME_SERVER}" in
  staging)
    ACME_URL="https://acme-staging-v02.api.letsencrypt.org/directory"
    # No node reads this prefix, so a staging certificate can never be installed.
    PREFIX="${SSM_PREFIX}-staging"
    ;;
  production)
    ACME_URL="https://acme-v02.api.letsencrypt.org/directory"
    PREFIX="${SSM_PREFIX}"
    ;;
  *) die_input "CERTIFICATES_ACME_SERVER must be staging or production" ;;
esac

read -r -a HOST_LIST <<< "${HOSTS//,/ }"
for host in "${HOST_LIST[@]}"; do
  [[ "${host}" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die_input "CERTIFICATES_HOSTS has an invalid host name: ${host}"
done

# One private directory for everything secret; removed on every way out we can catch.
WORK=""
cleanup() {
  [ -n "${WORK}" ] || return 0
  find "${WORK}" -type f -exec shred -u {} + 2> /dev/null
  rm -rf "${WORK}"
}
CHILD_PID=""

tree_pids() { # <pid>: the pid and all its descendants
  local child
  for child in $(pgrep -P "$1" 2> /dev/null); do tree_pids "${child}"; done
  echo "$1"
}

stop_child() {
  [ -n "${CHILD_PID}" ] || return 0
  local pids
  pids=$(tree_pids "${CHILD_PID}")
  # shellcheck disable=SC2086
  kill -TERM ${pids} 2> /dev/null
  sleep 1
  # shellcheck disable=SC2086
  kill -KILL ${pids} 2> /dev/null
  return 0
}

on_signal() { # <exit code>
  stop_child
  exit "$1"
}

# bash holds a trap until a foreground command ends, so long work runs in the background and
# is waited for: `wait` returns at once when a trapped signal arrives.
run_in_background() {
  local rc=0
  "$@" &
  CHILD_PID=$!
  wait "${CHILD_PID}" || rc=$?
  CHILD_PID=""
  return "${rc}"
}

trap cleanup EXIT
trap 'on_signal 143' TERM
trap 'on_signal 130' INT
trap 'on_signal 129' HUP

WORK=$(mktemp -d "${TMPDIR:-/tmp}/renew-certificates.XXXXXX") || die_input "could not create a temporary directory"

# ---------------------------------------------------------------- helpers

CURRENT_HOST=""

log() { echo "${CURRENT_HOST}: $1"; }

fail() {
  echo "ERROR: ${CURRENT_HOST}: $1" >&2
  exit 1
}

# Every call that can block is bounded, and killed when it ignores TERM.
aws_ssm() {
  timeout -k 5 "${AWS_TIMEOUT}" aws ssm "$@" --region "${REGION}"
}

# ssm_value <name> [decrypt]: the value on stdout.
# Returns 0, or 3 when the parameter does not exist, or 1 for any other error (unreachable, no permission).
ssm_value() {
  local error_file rc=0
  error_file=$(mktemp "${WORK}/error.XXXXXX") || return 1
  aws_ssm get-parameter --name "$1" --with-decryption --query Parameter.Value --output text 2> "${error_file}" || rc=$?
  if [ "${rc}" -ne 0 ]; then
    if grep -q ParameterNotFound "${error_file}"; then rc=3; else rc=1; fi
  fi
  rm -f "${error_file}"
  return "${rc}"
}

# put_parameter <name> <file> <String|SecureString> <overwrite|no-overwrite>
# The value goes in as file://, never on the command line.
put_parameter() {
  local flag="--${4}" key_args=() error_file
  [ "$3" = SecureString ] && key_args=(--key-id "${KMS_KEY}")
  error_file=$(mktemp "${WORK}/error.XXXXXX") || return 1
  if aws_ssm put-parameter --name "$1" --type "$3" "${key_args[@]}" --value "file://$2" "${flag}" --output text > /dev/null 2> "${error_file}"; then
    rm -f "${error_file}"
    return 0
  fi
  echo "ERROR: ${CURRENT_HOST}: aws said: $(head -c 300 "${error_file}" | tr '\n' ' ')" >&2
  rm -f "${error_file}"
  return 1
}

normalize_hex() {
  local hex
  hex=$(printf '%s' "$1" | tr 'A-F' 'a-f' | sed 's/^0*//')
  printf '%s' "${hex:-0}"
}

certificate_serial() {
  local serial_line
  serial_line=$(timeout -k 2 5 openssl x509 -in "$1" -noout -serial 2> /dev/null) || return 1
  normalize_hex "${serial_line#serial=}"
}

certificate_end_epoch() {
  local end_line
  end_line=$(timeout -k 2 5 openssl x509 -in "$1" -noout -enddate 2> /dev/null) || return 1
  date -u -d "${end_line#notAfter=}" +%s
}

epoch_to_iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# The epoch of an ISO 8601 date with an offset (what DateTime.from_iso8601/1 accepts), surrounding
# whitespace trimmed; fails for anything else, so a lenient `date -d` phrase is never a date.
iso_to_epoch() {
  local value
  value=$(printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [[ "${value}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})$ ]] || return 1
  date -u -d "${value}" +%s 2> /dev/null
}

# Whole days from now until the epoch, rounded down (negative once past).
days_until() {
  local seconds=$(($1 - $(date -u +%s)))
  if [ "${seconds}" -lt 0 ]; then
    echo $(((seconds - 86399) / 86400))
  else
    echo $((seconds / 86400))
  fi
}

# Same check as the node: only certificate blocks and whitespace, each block an X.509
# certificate. Names the part, never its content.
certificate_blocks_only() { # <file> <min> <max>
  timeout -k 2 30 python3 -c '
import re, subprocess, sys
text = open(sys.argv[1]).read()
low, high = int(sys.argv[2]), int(sys.argv[3])
block = r"-----BEGIN CERTIFICATE-----[A-Za-z0-9+/=\s]*?-----END CERTIFICATE-----"
blocks = re.findall(block, text)
ok = all(not piece.strip() for piece in re.split(block, text)) and low <= len(blocks) <= high
try:
    for pem in blocks if ok else []:
        result = subprocess.run(["openssl", "x509", "-noout"], input=pem.encode(), capture_output=True, timeout=5)
        if result.returncode != 0:
            ok = False
            break
except subprocess.TimeoutExpired:
    ok = False
sys.exit(0 if ok else 1)
' "$1" "$2" "$3"
}

# The set id a pointer value names, on stdout; fails for anything that is not a valid pointer.
pointer_set_id() {
  printf '%s' "$1" | timeout -k 2 5 python3 -c '
import json, re, sys
pointer = json.load(sys.stdin)
set_id, rollback = pointer["set_id"], pointer["rollback"]
assert isinstance(set_id, str) and re.fullmatch(r"[0-9a-f]+", set_id)
assert isinstance(rollback, bool)
print(set_id)
' 2> /dev/null
}

# What a set's not_after is, on stdout: an epoch, "missing" (no such parameter: a set that never got
# as far as its pointer) or "unreadable" (there, but not a date). Returns 1 only when SSM itself fails.
set_not_after_state() { # <root> <set_id>
  local value rc=0 epoch
  value=$(ssm_value "$1/sets/$2/not_after") || rc=$?
  case "${rc}" in
    0) iso_to_epoch "${value}" || echo unreadable ;;
    3) echo missing ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------- one host

# Sets RENEW to true or false; fails the host when SSM cannot be read.
decide_renewal() {
  local value rc=0 set_id epoch days
  RENEW=true
  value=$(ssm_value "${ROOT}/current") || rc=$?
  case "${rc}" in
    3) log "no pointer yet, issuing"; return 0 ;;
    0) ;;
    *) fail "could not read ${ROOT}/current (SSM unreachable or no permission), nothing issued" ;;
  esac
  set_id=$(pointer_set_id "${value}") || { log "pointer is not a valid pointer, issuing"; return 0; }
  rc=0
  value=$(ssm_value "${ROOT}/sets/${set_id}/not_after") || rc=$?
  case "${rc}" in
    3) log "pointer names set ${set_id} without not_after, issuing"; return 0 ;;
    0) ;;
    *) fail "could not read ${ROOT}/sets/${set_id}/not_after, nothing issued" ;;
  esac
  epoch=$(iso_to_epoch "${value}") || { log "not_after of set ${set_id} is unreadable, issuing"; return 0; }
  days=$(days_until "${epoch}")
  if [ "${days}" -lt "${RENEW_DAYS}" ]; then
    log "set ${set_id} has ${days} days left (renew under ${RENEW_DAYS}), issuing"
  else
    log "set ${set_id} has ${days} days left (renew under ${RENEW_DAYS}), nothing to do"
    RENEW=false
  fi
}

restore_account() {
  local value rc=0
  ACCOUNT_STORED=false
  value=$(ssm_value "${PREFIX}/_acme_account/accounts") || rc=$?
  case "${rc}" in
    0)
      printf '%s' "${value}" | base64 -d > "${HOST_DIR}/account.tgz" || fail "the stored ACME account is not valid base64"
      tar -xzf "${HOST_DIR}/account.tgz" -C "${CONFIG_DIR}" || fail "the stored ACME account is not a valid archive"
      rm -f "${HOST_DIR}/account.tgz"
      ACCOUNT_STORED=true
      ;;
    3) log "no ACME account stored yet, certbot registers a new one" ;;
    *) fail "could not read ${PREFIX}/_acme_account/accounts, nothing issued" ;;
  esac
}

# A new account is registered and measured BEFORE a certificate is issued, so a refusal here never
# throws an issued certificate away.
register_and_store_account() {
  run_certbot_scrubbed register --non-interactive --agree-tos --no-eff-email --email "${ACME_EMAIL}" --server "${ACME_URL}" \
    --config-dir "${CONFIG_DIR}" --work-dir "${HOST_DIR}/work" --logs-dir "${HOST_DIR}/logs" > "${HOST_DIR}/certbot.out" 2>&1 \
    || show_certbot_failure_and_fail "certbot could not register an ACME account, nothing issued"
  [ -d "${CONFIG_DIR}/accounts" ] || fail "certbot left no ACME account to store, nothing issued"
  tar -czf - -C "${CONFIG_DIR}" accounts | base64 -w0 > "${HOST_DIR}/account.b64" || fail "could not pack the ACME account"
  [ "$(wc -c < "${HOST_DIR}/account.b64")" -le "${MAX_PART_BYTES}" ] \
    || fail "the ACME account is over ${MAX_PART_BYTES} bytes: use the advanced tier for ${PREFIX}/_acme_account/accounts, nothing issued"
  put_parameter "${PREFIX}/_acme_account/accounts" "${HOST_DIR}/account.b64" SecureString no-overwrite \
    || fail "could not write ${PREFIX}/_acme_account/accounts, nothing issued"
  log "ACME account registered and stored"
}

show_certbot_failure_and_fail() { # <message>
  echo "ERROR: ${CURRENT_HOST}: certbot failed, last lines of its output:" >&2
  tail -n 20 "${HOST_DIR}/certbot.out" | grep -vF -f "${HOST_DIR}/redact.txt" | sed 's/^/    /' >&2
  rm -f "${HOST_DIR}/cloudflare.ini" "${HOST_DIR}/redact.txt"
  fail "$1"
}

# certbot gets no AWS_* variable (it needs none, and the runner's credentials must stay out of its
# reach and its plugins') and never the DNS token variable (already unset above); a subshell, so
# the aws calls of this script keep theirs.
run_certbot_scrubbed() (
  for name in $(compgen -e | grep '^AWS_'); do unset "${name}"; done
  exec timeout -k 10 "${CERTBOT_TIMEOUT}" certbot "$@"
)

write_credentials() {
  printf 'dns_cloudflare_api_token = %s\n' "${DNS_TOKEN}" > "${HOST_DIR}/cloudflare.ini"
  # Lines certbot's own output may never show: the token and any key block.
  printf '%s\n%s\n' "${DNS_TOKEN}" "PRIVATE KEY" > "${HOST_DIR}/redact.txt"
}

run_certbot() {
  local chain_args=()
  [ -n "${PREFERRED_CHAIN}" ] && chain_args=(--preferred-chain "${PREFERRED_CHAIN}")
  run_certbot_scrubbed certonly \
    --dns-cloudflare --dns-cloudflare-credentials "${HOST_DIR}/cloudflare.ini" \
    --key-type "${KEY_TYPE}" --cert-name "${HOST}" -d "${HOST}" \
    --non-interactive --agree-tos --no-eff-email --email "${ACME_EMAIL}" --server "${ACME_URL}" \
    "${chain_args[@]}" \
    --config-dir "${CONFIG_DIR}" --work-dir "${HOST_DIR}/work" --logs-dir "${HOST_DIR}/logs" \
    > "${HOST_DIR}/certbot.out" 2>&1
}

issue_certificate() {
  mkdir -p "${CONFIG_DIR}" "${HOST_DIR}/work" "${HOST_DIR}/logs" "${HOST_DIR}/set" || fail "could not create the working directories"
  write_credentials
  restore_account
  [ "${ACCOUNT_STORED}" = true ] || register_and_store_account
  run_certbot || show_certbot_failure_and_fail "certbot failed, nothing written"
  rm -f "${HOST_DIR}/cloudflare.ini" "${HOST_DIR}/redact.txt"
}

# Copies certbot's three files so every check and every write reads the same bytes.
collect_parts() {
  local part
  for part in cert chain privkey; do
    [ -s "${CONFIG_DIR}/live/${HOST}/${part}.pem" ] || fail "certbot did not produce ${part}.pem"
    cp "${CONFIG_DIR}/live/${HOST}/${part}.pem" "${HOST_DIR}/set/${part}" || fail "could not read ${part}.pem"
  done
}

check_part_sizes() {
  local part size oversized=""
  for part in cert chain privkey; do
    size=$(wc -c < "${HOST_DIR}/set/${part}" | tr -d ' ')
    if [ "${size}" -gt "${MAX_PART_BYTES}" ]; then
      echo "ERROR: ${CURRENT_HOST}: ${part} is ${size} bytes, over the ${MAX_PART_BYTES} bytes of a standard SSM parameter: use the advanced tier for this parameter" >&2
      oversized="${oversized} ${part}"
    fi
  done
  [ -z "${oversized}" ] || fail "nothing written for this host (oversized:${oversized})"
}

# The checks a node makes before it installs a set, all before the first write.
check_set_before_publishing() {
  local cert_pubkey key_pubkey
  certificate_blocks_only "${HOST_DIR}/set/cert" 1 1 || fail "cert is not made of certificate blocks only (or openssl timed out), nothing written"
  certificate_blocks_only "${HOST_DIR}/set/chain" 1 100 || fail "chain is not made of certificate blocks only (or openssl timed out), nothing written"

  SERIAL=$(certificate_serial "${HOST_DIR}/set/cert") || fail "cert is not a readable certificate (or openssl timed out), nothing written"
  SET_ID=${SERIAL}

  cert_pubkey=$(timeout -k 2 5 openssl x509 -in "${HOST_DIR}/set/cert" -noout -pubkey 2> /dev/null) || fail "could not read the certificate's public key"
  key_pubkey=$(timeout -k 2 5 openssl pkey -in "${HOST_DIR}/set/privkey" -pubout 2> /dev/null) || fail "could not read the private key"
  [ "${cert_pubkey}" = "${key_pubkey}" ] || fail "private key does not match the certificate, nothing written"

  END_EPOCH=$(certificate_end_epoch "${HOST_DIR}/set/cert") || fail "could not read the certificate's end date"
  [ "${END_EPOCH}" -gt "$(date -u +%s)" ] || fail "certificate has expired, nothing written"

  timeout -k 2 5 openssl verify -untrusted "${HOST_DIR}/set/chain" "${HOST_DIR}/set/cert" > "${HOST_DIR}/verify.out" 2>&1 \
    || fail "chain does not validate the certificate: $(tr '\n' ' ' < "${HOST_DIR}/verify.out")"
}

# The four parts first, never overwriting; the pointer last.
publish_set() {
  local set_root="${ROOT}/sets/${SET_ID}" part
  # No trailing newline: the value is parsed as stored by DateTime.from_iso8601/1.
  printf '%s' "$(epoch_to_iso "${END_EPOCH}")" > "${HOST_DIR}/set/not_after"
  put_parameter "${set_root}/cert" "${HOST_DIR}/set/cert" String no-overwrite || fail "could not write ${set_root}/cert, pointer not moved"
  put_parameter "${set_root}/chain" "${HOST_DIR}/set/chain" String no-overwrite || fail "could not write ${set_root}/chain, pointer not moved"
  put_parameter "${set_root}/privkey" "${HOST_DIR}/set/privkey" SecureString no-overwrite || fail "could not write ${set_root}/privkey, pointer not moved"
  put_parameter "${set_root}/not_after" "${HOST_DIR}/set/not_after" String no-overwrite || fail "could not write ${set_root}/not_after, pointer not moved"
  printf '{"set_id": "%s", "rollback": false}' "${SET_ID}" > "${HOST_DIR}/set/current"
  put_parameter "${ROOT}/current" "${HOST_DIR}/set/current" String overwrite || fail "could not write ${ROOT}/current, pointer not moved"
  log "published set ${SET_ID} (not_after $(epoch_to_iso "${END_EPOCH}")), pointer moved"
}

# Keeps the set `current` names NOW (read again, an operator may have rolled back since the
# write) and the one `mix deploy_ex.certificates.rollback` would choose for it: the other set with
# the latest not_after. Ties keep every tied set. Rollback refuses over a set whose not_after it cannot
# read, so such a set is never ranked here and never deleted (kept, with a warning naming it): an
# operator decides. A set with NO not_after was never pointed at (the pointer is written after the
# date), so it is junk of a killed run and is deleted. Within a deleted set not_after goes last, so
# a half-deleted set still ranks as the old set it is.
apply_retention() {
  local value rc=0 current_id names set_id state best=-1 part
  local deletable=() unreadable=()
  declare -A epochs=()
  value=$(ssm_value "${ROOT}/current") || rc=$?
  [ "${rc}" -eq 0 ] || fail "published, but could not read ${ROOT}/current for retention: nothing deleted"
  current_id=$(pointer_set_id "${value}") || fail "published, but ${ROOT}/current is not a valid pointer for retention: nothing deleted"

  names=$(aws_ssm get-parameters-by-path --path "${ROOT}/sets" --recursive --query 'Parameters[].Name' --output text) \
    || fail "published, but could not list ${ROOT}/sets for retention: nothing deleted"
  while read -r set_id; do
    [ -n "${set_id}" ] && [ "${set_id}" != None ] && [ "${set_id}" != "${current_id}" ] || continue
    state=$(set_not_after_state "${ROOT}" "${set_id}") || fail "published, but could not read not_after of set ${set_id}: nothing deleted"
    case "${state}" in
      missing) deletable+=("${set_id}") ;;
      unreadable) unreadable+=("${set_id}") ;;
      *)
        epochs[${set_id}]=${state}
        [ "${state}" -gt "${best}" ] && best=${state}
        ;;
    esac
  done < <(printf '%s\n' "${names}" | tr '\t' '\n' | sed -n 's#.*/sets/\([^/]*\)/[^/]*$#\1#p' | sort -u)

  for set_id in ${unreadable[@]+"${unreadable[@]}"}; do
    echo "WARNING: ${CURRENT_HOST}: set ${set_id} has an unreadable not_after, kept: rollback refuses until it is fixed or deleted by hand" >&2
  done
  for set_id in "${!epochs[@]}"; do
    [ "${epochs[${set_id}]}" -lt "${best}" ] && deletable+=("${set_id}")
  done
  for set_id in ${deletable[@]+"${deletable[@]}"}; do
    [ "${set_id}" != "${current_id}" ] || continue
    for part in cert chain privkey not_after; do
      delete_parameter "${ROOT}/sets/${set_id}/${part}" || fail "could not delete ${ROOT}/sets/${set_id}/${part}"
    done
    log "deleted old set ${set_id}"
  done
}

delete_parameter() {
  local error_file
  error_file=$(mktemp "${WORK}/error.XXXXXX") || return 1
  if aws_ssm delete-parameter --name "$1" > /dev/null 2> "${error_file}" || grep -q ParameterNotFound "${error_file}"; then
    rm -f "${error_file}"
    return 0
  fi
  rm -f "${error_file}"
  return 1
}

process_host() {
  HOST=$1
  CURRENT_HOST=$1
  ROOT="${PREFIX}/${HOST}"
  HOST_DIR="${WORK}/${HOST_INDEX}"
  CONFIG_DIR="${HOST_DIR}/config"

  decide_renewal
  [ "${RENEW}" = true ] || return 0
  issue_certificate
  collect_parts
  check_part_sizes
  check_set_before_publishing
  publish_set
  apply_retention
}

# ---------------------------------------------------------------- status

# Prints one line per host; returns 1 when the host is under the alert threshold or unreadable.
host_status() {
  local host=$1 value rc=0 set_id days epoch iso
  value=$(ssm_value "${PREFIX}/${host}/current") || rc=$?
  case "${rc}" in
    0) ;;
    3) echo "${host}: not set (no pointer) ALERT"; return 1 ;;
    *) echo "${host}: ALERT could not read the pointer"; return 1 ;;
  esac
  set_id=$(pointer_set_id "${value}") || { echo "${host}: ALERT pointer is not valid"; return 1; }
  rc=0
  value=$(ssm_value "${PREFIX}/${host}/sets/${set_id}/not_after") || rc=$?
  [ "${rc}" -eq 0 ] || { echo "${host}: ALERT set ${set_id} has no readable not_after"; return 1; }
  epoch=$(iso_to_epoch "${value}") || { echo "${host}: ALERT set ${set_id} has an unreadable not_after"; return 1; }
  iso=$(epoch_to_iso "${epoch}")
  days=$(days_until "${epoch}")
  if [ "${days}" -lt "${ALERT_DAYS}" ]; then
    echo "${host} set ${set_id} notAfter ${iso} ${days} days left ALERT (under ${ALERT_DAYS})"
    return 1
  fi
  echo "${host} set ${set_id} notAfter ${iso} ${days} days left"
}

# ---------------------------------------------------------------- main

echo "ACME server: ${ACME_SERVER}, SSM prefix: ${PREFIX}"

failed_hosts=""
HOST_INDEX=0
for host in "${HOST_LIST[@]}"; do
  HOST_INDEX=$((HOST_INDEX + 1))
  echo "== ${host}"
  # A subshell per host, in the background: a failing host never takes the next one down, and a
  # TERM to this script stops the host's whole process tree at once.
  run_in_background process_host "${host}" || failed_hosts="${failed_hosts} ${host}"
done

echo "== status"
status_failed=false
for host in "${HOST_LIST[@]}"; do
  run_in_background host_status "${host}" || status_failed=true
done

if [ -n "${failed_hosts}" ] || [ "${status_failed}" = true ]; then
  [ -z "${failed_hosts}" ] || echo "ERROR: failed this run:${failed_hosts}" >&2
  exit 1
fi
