#!/usr/bin/env bash
set -euo pipefail

operation=renew
legacy=0
SCRIPT_DIR=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$SCRIPT_DIR/common.sh"

deploy_tmp=
deploy_swapped=0

usage() {
  printf 'Usage: %s --config /path/to/autorenew.conf\n       %s /path/to/lego /path/to/.lego/certificates nas.example.com https://ca.example.com/acme/directory\n' "$0" "$0"
}

restart_services() {
  local service failed=0
  for service in "$QTHTTPD_SCRIPT" "$STUNNEL_SCRIPT"; do
    if ! "$service" restart; then
      printf '%s: restart failed for %s.\n' "$operation" "$service" >&2
      failed=1
    fi
  done
  return "$failed"
}

finish_deployment() {
  if (( deploy_swapped )); then
    printf '%s: restoring the previous QNAP PEM.\n' "$operation" >&2
    if [[ -f $deploy_tmp/previous.pem ]]; then
      if ! mv -f -- "$deploy_tmp/previous.pem" "$target"; then
        printf '%s: rollback failed. Previous PEM saved at %s/previous.pem.\n' "$operation" "$deploy_tmp" >&2
        return
      fi
    elif ! rm -f -- "$target"; then
      printf '%s: rollback failed. Could not clear %s.\n' "$operation" "$target" >&2
      return
    fi
    restart_services || printf '%s: one or more services could not be restarted after rollback.\n' "$operation" >&2
  fi
  if [[ -n $deploy_tmp ]]; then
    rm -rf -- "$deploy_tmp"
  fi
}

configure_renewal() {
  WEBROOT=${WEBROOT:-/share/Web}
  RENEW_DAYS=${RENEW_DAYS:-0}
  STUNNEL_PEM=${STUNNEL_PEM:-/etc/stunnel/stunnel.pem}
  QTHTTPD_SCRIPT=${QTHTTPD_SCRIPT:-/etc/init.d/Qthttpd.sh}
  STUNNEL_SCRIPT=${STUNNEL_SCRIPT:-/etc/init.d/stunnel.sh}

  [[ $WEBROOT == /* && -d $WEBROOT && -w $WEBROOT && -x $WEBROOT ]] ||
    fail 'WEBROOT must be an absolute path to a writable directory.'
  [[ $RENEW_DAYS =~ ^(0|[1-9][0-9]*)$ ]] || fail 'RENEW_DAYS must be a nonnegative integer.'
  [[ $STUNNEL_PEM == /* && $QTHTTPD_SCRIPT == /* && $STUNNEL_SCRIPT == /* &&
    -x $QTHTTPD_SCRIPT && -x $STUNNEL_SCRIPT ]] ||
    fail 'Set an absolute QNAP PEM path and provide both executable service scripts.'
  command -v openssl >/dev/null || fail 'OpenSSL is required to validate the certificate and key.'
}

repair_http_webroot() {
  local well_known="${WEBROOT%/}/.well-known"
  local challenge_dir="$well_known/acme-challenge"
  local file token authorization
  stage='HTTP-01 webroot permissions'

  # Grant traversal to directories created under the previous umask. Leave symlink targets alone.
  if [[ ! -d $well_known || -L $well_known || -L $challenge_dir ]]; then
    return
  fi
  if [[ -O $well_known ]]; then
    chmod a+x "$well_known"
  fi
  if [[ ! -d $challenge_dir ]]; then
    return
  fi
  if [[ -O $challenge_dir ]]; then
    chmod a+x "$challenge_dir"
  fi

  # Writing a reused token does not change its mode. Only repair ACME key authorizations.
  for file in "$challenge_dir"/*; do
    [[ -f $file && ! -L $file && -O $file ]] || continue
    token=${file##*/}
    [[ $token =~ ^[a-zA-Z0-9_-]{22,}$ ]] || continue
    authorization=
    IFS= read -r -n "$(( ${#token} + 45 ))" authorization <"$file" || :
    if [[ $authorization == "$token."* && ${authorization#"$token."} =~ ^[a-zA-Z0-9_-]{43}$ ]]; then
      chmod a+r "$file"
    fi
  done
}

resolve_target() {
  local link depth=0
  target=$(absolute_entry "$STUNNEL_PEM") || fail 'Could not resolve the QNAP PEM path.'
  while [[ -L $target ]]; do
    (( depth < 40 )) || fail 'Could not resolve the QNAP PEM symlink chain.'
    depth=$((depth + 1))
    link=$(readlink "$target") || fail 'Could not read the QNAP PEM symlink.'
    if [[ $link != /* ]]; then
      link="${target%/*}/$link"
    fi
    target=$(absolute_entry "$link") || fail 'Could not resolve the QNAP PEM symlink target.'
  done
  [[ $target != "$LEGO_STORE" && $target != "$LEGO_STORE/"* &&
    $target != "${BACKUP_FILE:-}" && ( ! -e $target || -f $target ) ]] ||
    fail 'The QNAP PEM must be a regular file separate from lego state and the backup.'
}

validate_certificate() {
  local cert_pubkey key_pubkey
  stage='certificate validation'
  complete_file "$cert.crt" && complete_file "$cert.key" && complete_file "$cert.json" ||
    fail 'lego did not leave a complete certificate and key.'
  # Trust the local leaf for this check. It verifies the hostname and validity dates.
  openssl verify -partial_chain -trusted "$cert.crt" -verify_hostname "$DOMAIN" "$cert.crt" >/dev/null ||
    fail 'The certificate is invalid, expired, or does not match the configured hostname.'
  cert_pubkey=$(openssl x509 -in "$cert.crt" -noout -pubkey)
  key_pubkey=$(openssl pkey -in "$cert.key" -passin pass: -pubout </dev/null)
  [[ -n $cert_pubkey && $cert_pubkey == "$key_pubkey" ]] ||
    fail 'The certificate and private key do not match.'
}

deploy_certificate() {
  local cmp_status=1
  stage='PEM deployment'
  deploy_tmp=$(mktemp -d "${target%/*}/.autorenew-pem.XXXXXX")
  cat -- "$cert.key" "$cert.crt" >"$deploy_tmp/new.pem"
  if [[ -f $target ]]; then
    cmp_status=0
    cmp -s "$deploy_tmp/new.pem" "$target" || cmp_status=$?
    (( cmp_status <= 1 )) || fail 'Could not compare the current and new PEM.'
  fi
  if (( cmp_status == 0 )); then
    if [[ ! -f $pending ]]; then
      printf '%s: the current certificate is already installed.\n' "$operation"
      return
    fi
  else
    if [[ -f $target ]]; then
      cp -p -- "$target" "$deploy_tmp/previous.pem"
    fi
    : >"$pending"
    deploy_swapped=1
    mv -f -- "$deploy_tmp/new.pem" "$target"
  fi

  stage='QNAP service restart'
  restart_services || fail 'The certificate could not be activated. Deployment will be retried.'
  deploy_swapped=0
  rm -f -- "$pending"
  success_message="The certificate for $DOMAIN is installed and both QNAP services restarted successfully."
  printf '%s\n' "$success_message"
}

if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then
  usage
  exit 0
elif [[ $# == 2 && $1 == --config ]]; then
  load_config "$2"
elif [[ $# == 4 && $1 != -* ]]; then
  legacy=1
  LEGO_BIN=$1
  cert_path=${2%/}
  [[ $cert_path == /*/certificates ]] || fail 'The legacy certificate path must be an absolute path ending in /certificates.'
  LEGO_STORE=${cert_path%/certificates}
  DOMAIN=$3
  ACME_URL=$4
  RENEW_DAYS=${RENEW_DAYS:-30}
else
  usage >&2
  exit 1
fi

configure_email
configure_common
stage='renewal configuration'
configure_renewal
lock_operation
stage='QNAP PEM path validation'
resolve_target
prepare_store
if (( new_account )); then
  register_account
  backup_store
fi

cert="$LEGO_STORE/certificates/$DOMAIN"
pending="$LEGO_STORE/.qnap-restart-pending"
stage='deployment state validation'
[[ ! -L $pending && ( ! -e $pending || -f $pending ) ]] ||
  fail 'The deployment restart marker is not a regular file.'
renew_options=(--domains "$DOMAIN" --cert.name "$DOMAIN" --http --http.webroot "$WEBROOT" --pem)
if [[ $RENEW_DAYS != 0 ]]; then
  renew_options+=(--renew-days "$RENEW_DAYS")
fi
repair_http_webroot
stage='ACME certificate issuance or renewal'
if (
  # lego creates HTTP-01 files with mode 644 and its private keys with mode 600.
  umask 022
  exec "$LEGO_BIN" run --path "$LEGO_STORE" "${lego_options[@]}" "${renew_options[@]}" --http-timeout 30 </dev/null
); then
  validate_certificate
else
  fail 'lego run failed. See the job output above for details.' "$?"
fi

backup_store
deploy_certificate
