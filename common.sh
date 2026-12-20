# Sourced by register.sh and renew.sh.
umask 077

stage=configuration
mail_ready=0
success_message=
backup_tmp=
restore_tmp=
registration_tmp=
new_account=0
lock_dir=
lock_owner=

fail() {
  printf '%s: %s\n' "$operation" "$1" >&2
  exit "${2:-1}"
}

send_email() {
  local subject=$1 message=$2 date_header
  date_header=$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000') || return 1
  local args=(--silent --show-error --proto '=smtp,smtps' --ssl-reqd
    --connect-timeout 10 --max-time 30 --url "$SMTP_URL"
    --mail-from "$MAIL_FROM" --mail-rcpt "$MAIL_TO" --upload-file -)
  if [[ -n $SMTP_NETRC_FILE ]]; then
    args+=(--netrc-file "$SMTP_NETRC_FILE")
  fi

  printf 'Date: %s\r\nFrom: %s\r\nTo: %s\r\nSubject: QNAP AutoRenew %s [%s]\r\n\r\n%s\r\n' \
    "$date_header" "$MAIL_FROM" "$MAIL_TO" "$subject" "${DOMAIN:-QNAP}" "$message" |
    "$CURL_BIN" -q "${args[@]}"
}

finish() {
  local status=$1
  trap - EXIT
  trap '' HUP INT TERM
  set +e

  if declare -F finish_deployment >/dev/null; then
    finish_deployment
  fi
  [[ -z $restore_tmp ]] || rm -rf -- "$restore_tmp"
  [[ -z $registration_tmp ]] || rm -rf -- "$registration_tmp"
  [[ -z $backup_tmp ]] || rm -f -- "$backup_tmp"
  if [[ -n $lock_owner ]] && ! release_lock "$lock_owner"; then
    printf '%s: could not remove the lock at %s.\n' "$operation" "$lock_dir" >&2
    if (( status == 0 )); then
      stage='operation lock cleanup'
      status=1
    fi
  fi

  if (( status != 0 )); then
    printf '%s: failed during %s (exit %s).\n' "$operation" "$stage" "$status" >&2
    if (( mail_ready )) && ! send_email 'failed' "$operation failed during $stage (exit $status). See the NAS job output for details."; then
      printf '%s: failure email could not be delivered.\n' "$operation" >&2
    fi
  elif [[ -n $success_message ]] && (( mail_ready )); then
    if ! send_email 'certificate installed' "$success_message"; then
      printf '%s: certificate installed, but the success email could not be delivered.\n' "$operation" >&2
      status=1
    fi
  fi
  exit "$status"
}

trap 'finish "$?"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

private_file() {
  local listing
  [[ -f $1 && ! -L $1 && -O $1 && -r $1 ]] || return 1
  listing=$(LC_ALL=C ls -ld -- "$1") || return 1
  [[ ${listing:4:6} == '------' ]]
}

email_address() {
  [[ $1 =~ ^[a-zA-Z0-9.!_%+-]+@[a-zA-Z0-9.-]+$ ]]
}

load_config() {
  [[ $1 == /* ]] && private_file "$1" ||
    fail 'Use an absolute path to a private config file owned by the user running this script (mode 600).'
  # The administrator supplies this file as Bash assignments.
  source "$1"
}

configure_email() {
  SMTP_URL=${SMTP_URL:-}
  MAIL_FROM=${MAIL_FROM:-}
  MAIL_TO=${MAIL_TO:-}
  SMTP_NETRC_FILE=${SMTP_NETRC_FILE:-}
  CURL_BIN=${CURL_BIN:-curl}
  if [[ -z $SMTP_URL && -z $MAIL_FROM && -z $MAIL_TO && -z $SMTP_NETRC_FILE ]]; then
    return
  fi

  [[ $SMTP_URL =~ ^smtps?://[^/@[:space:]]+/?$ ]] &&
    email_address "$MAIL_FROM" && email_address "$MAIL_TO" ||
    fail 'Set SMTP_URL to an smtp:// or smtps:// relay without credentials and set MAIL_FROM and MAIL_TO to single addresses.'
  if [[ -n $SMTP_NETRC_FILE ]]; then
    [[ $SMTP_NETRC_FILE == /* ]] && private_file "$SMTP_NETRC_FILE" ||
      fail 'SMTP_NETRC_FILE must be an absolute path to an owned, private file (mode 600).'
  fi
  mail_ready=1
}

# Resolve share aliases even when the final path has not been created yet.
absolute_entry() {
  local path=${1%/} parent tail=
  [[ $path == /* ]] || return 1
  while :; do
    [[ -n ${path##*/} && ${path##*/} != . && ${path##*/} != .. ]] || return 1
    tail="/${path##*/}$tail"
    path=${path%/*}
    if [[ -d $path/ ]]; then
      parent=$(cd -P -- "$path/" && pwd -P) || return 1
      printf '%s%s\n' "${parent%/}" "$tail"
      return
    fi
    [[ ${2:-} == allow_missing && ! -e $path && ! -L $path ]] || return 1
  done
}

configure_common() {
  local authority version home_path
  DOMAIN=${DOMAIN:-}
  [[ $DOMAIN =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ ]] ||
    fail 'Set DOMAIN to the NAS hostname (an ASCII fully qualified domain name).'
  ACME_EMAIL=${ACME_EMAIL:-admin@$DOMAIN}
  email_address "$ACME_EMAIL" || fail 'Set ACME_EMAIL to a single address.'
  account_id=${LEGO_ACCOUNT_ID:-$ACME_EMAIL}
  [[ $account_id =~ ^[a-zA-Z0-9][a-zA-Z0-9._@%+!-]*$ ]] ||
    fail 'LEGO_ACCOUNT_ID must be a single account identifier.'
  [[ ${ACME_URL:-} =~ ^https?://[^[:space:]]+$ ]] ||
    fail 'Set ACME_URL to the ACME directory URL.'
  authority=${ACME_URL#*://}
  authority=${authority%%[/?#]*}
  [[ -n $authority && $authority != *[@%\\]* ]] ||
    fail 'ACME_URL must contain a server host without credentials.'
  account_dir="accounts/${authority//:/_}/$account_id"

  LEGO_BIN=${LEGO_BIN:-$SCRIPT_DIR/lego}
  [[ $LEGO_BIN == /* && -f $LEGO_BIN && -x $LEGO_BIN ]] || fail 'LEGO_BIN must be an absolute path to an executable.'
  stage='lego version check'
  version=$("$LEGO_BIN" --version) || fail 'Could not run lego --version.'
  [[ $version =~ version[[:space:]]+v?5\. ]] || fail 'This script requires lego v5.'

  stage='storage configuration'
  LEGO_STORE=$(absolute_entry "${LEGO_STORE:-$SCRIPT_DIR/.lego}" allow_missing) ||
    fail 'LEGO_STORE must be an absolute path to a dedicated directory.'
  [[ ! -L $LEGO_STORE ]] || fail 'LEGO_STORE must be a directory, with symlinks allowed only in its parent path.'
  home_path=
  if [[ -n ${HOME:-} && -d $HOME ]]; then
    home_path=$(cd -P -- "$HOME" && pwd -P) || fail 'HOME could not be resolved.'
  elif [[ -n ${HOME:-} ]]; then
    home_path=$(absolute_entry "$HOME" allow_missing) || fail 'HOME could not be resolved.'
  fi
  [[ -z $home_path || $LEGO_STORE != "$home_path" ]] || fail 'Use a dedicated subdirectory for the lego store.'

  if [[ -n ${BACKUP_FILE:-} ]]; then
    BACKUP_FILE=$(absolute_entry "$BACKUP_FILE") ||
      fail 'BACKUP_FILE must be an absolute path with an existing parent on a persistent share.'
    [[ $BACKUP_FILE != "$LEGO_STORE" && $BACKUP_FILE != "$LEGO_STORE/"* &&
      ( -z $home_path || ( $BACKUP_FILE != "$home_path" && $BACKUP_FILE != "$home_path/"* ) ) ]] ||
      fail 'The backup must be outside the lego store and the home directory.'
  elif [[ -n $home_path && ( $LEGO_STORE == "$home_path" || $LEGO_STORE == "$home_path/"* ) ]]; then
    fail 'A BACKUP_FILE on a persistent share is required for lego storage in HOME.'
  fi
  [[ -d ${LEGO_STORE%/*}/ || ( -n $home_path && $LEGO_STORE == "$home_path/"* ) ]] ||
    fail 'The parent of the lego store must exist on the NAS share.'

  lego_options=(--server "$ACME_URL" --email "$ACME_EMAIL"
    --account-id "$account_id" --key-type rsa2048 --accept-tos)
}

release_lock() {
  # Only the process that removes this specific owner directory can remove the lock.
  rmdir -- "$1" && rmdir -- "$lock_dir"
}

clear_stale_lock() {
  local pid
  [[ -d $lock_dir && ! -L $lock_dir && -O $lock_dir ]] || return 1
  set -- "$lock_dir"/pid.*
  [[ $# == 1 && -d $1 && ! -L $1 && -O $1 ]] || return 1
  pid=${1##*/pid.}
  pid=${pid%%.*}
  [[ $pid =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$pid" 2>/dev/null || return 1
  release_lock "$1" 2>/dev/null
}

lock_operation() {
  local lock_file
  stage='operation lock'
  lock_file=$(absolute_entry "${LOCK_FILE:-$SCRIPT_DIR/.autorenew.lock}") ||
    fail 'LOCK_FILE must be an absolute path with an existing parent directory.'
  lock_dir="$lock_file.d"
  [[ $lock_dir != "$LEGO_STORE" && $lock_dir != "$LEGO_STORE/"* ]] ||
    fail 'The lock directory must be outside the lego store.'

  if ! mkdir -- "$lock_dir" 2>/dev/null; then
    if ! clear_stale_lock || ! mkdir -- "$lock_dir" 2>/dev/null; then
      fail "Could not acquire the lock at $lock_dir. Check for another registration or renewal run and verify the lock path is writable."
    fi
  fi
  if ! lock_owner=$(mktemp -d "$lock_dir/pid.$$.XXXXXX"); then
    rmdir -- "$lock_dir" || :
    fail "Could not record the owner of the lock at $lock_dir."
  fi
}

complete_file() {
  [[ -f $1 && ! -L $1 && -s $1 && -r $1 ]]
}

account_is_ready() {
  local account="$1/$account_dir" directory entries
  for directory in "$1/accounts" "${account%/*}" "$account"; do
    [[ ! -L $directory && ( ! -e $directory || -d $directory ) ]] ||
      fail "Expected a lego account directory at $directory."
  done
  [[ ! -d $account/keys ]] ||
    fail "The store has v4 account keys at $account/keys. Back it up and run lego migrate before continuing."
  if complete_file "$account/account.json" && complete_file "$account/$account_id.key"; then
    return 0
  fi
  if [[ -d $account ]]; then
    entries=$(find "$account" -mindepth 1 -maxdepth 1 -print) ||
      fail "Could not inspect the lego account directory at $account."
    [[ -z $entries ]] ||
      fail "Incomplete ACME account at $account. Restore account.json and $account_id.key from the same backup."
  fi
  return 1
}

validate_cert_files() {
  local cert="$1/certificates/$DOMAIN"
  if [[ -e $cert.crt || -L $cert.crt || -e $cert.key || -L $cert.key ||
    -e $cert.json || -L $cert.json || -e $cert.issuer.crt || -e $cert.pem ]]; then
    complete_file "$cert.crt" && complete_file "$cert.key" && complete_file "$cert.json" ||
      fail 'The store has an incomplete certificate. Recover the full store before continuing.'
  fi
}

validate_store() {
  account_is_ready "$1" ||
    fail "No ACME account found at $1/$account_dir. Check LEGO_STORE, ACME_URL, and ACME_EMAIL or LEGO_ACCOUNT_ID."
  validate_cert_files "$1"
}

restore_store() {
  local entry listing
  stage='storage restore'
  mkdir -p -- "${LEGO_STORE%/*}/"
  restore_tmp=$(mktemp -d "${LEGO_STORE%/*}/.lego-restore.XXXXXX")
  # Refuse links, special files, and entries outside the archive root before extraction.
  listing=$(LC_ALL=C tar -tvzf "$BACKUP_FILE") || fail 'The backup archive could not be read.'
  while IFS= read -r entry; do
    case $entry in
      d*|-*) ;;
      *) fail 'The backup archive contains unsupported entries.' ;;
    esac
  done <<<"$listing"
  listing=$(LC_ALL=C tar -tzf "$BACKUP_FILE") || fail 'The backup archive could not be read.'
  while IFS= read -r entry; do
    case $entry in
      ./*) [[ /$entry/ != */../* ]] || fail 'The backup archive contains an invalid path.' ;;
      *) fail 'The backup archive contains an invalid path.' ;;
    esac
  done <<<"$listing"
  tar -xzf "$BACKUP_FILE" -C "$restore_tmp"
  chmod -R go-rwx "$restore_tmp"
  validate_store "$restore_tmp"

  # rmdir refuses to disturb files if something populated the empty store.
  if [[ -d $LEGO_STORE ]]; then
    rmdir -- "$LEGO_STORE"
  fi
  mv -- "$restore_tmp" "$LEGO_STORE"
  restore_tmp=
  printf '%s: restored lego state from backup.\n' "$operation"
}

prepare_store() {
  local first_entry= backup_entries entry old_keys
  stage='storage validation'
  if [[ -n ${BACKUP_FILE:-} && ( -e $BACKUP_FILE || -L $BACKUP_FILE ) ]]; then
    private_file "$BACKUP_FILE" || fail 'The backup must be an owned, private regular file (mode 600).'
  fi
  if [[ -e $LEGO_STORE ]]; then
    [[ -d $LEGO_STORE && -r $LEGO_STORE && -x $LEGO_STORE ]] || fail 'Cannot read the lego store.'
    first_entry=$(find "$LEGO_STORE" -mindepth 1 -maxdepth 1 -print)
  fi
  if [[ -n $first_entry ]]; then
    validate_cert_files "$LEGO_STORE"
    backup_entries=
    if [[ -n ${BACKUP_FILE:-} && -f $BACKUP_FILE ]]; then
      backup_entries=$(tar -tzf "$BACKUP_FILE") ||
        fail 'The existing backup archive could not be read. Move it aside before creating a new backup.'
    fi
    if ! account_is_ready "$LEGO_STORE"; then
      [[ $operation == register ]] ||
        fail "No ACME account found at $LEGO_STORE/$account_dir. Check the configured CA and account, or run register.sh for initial setup."
      for old_keys in "$LEGO_STORE"/accounts/*/*/keys; do
        [[ ! -d $old_keys ]] ||
          fail "The store has v4 account keys at $old_keys. Back it up and run lego migrate before registering."
      done
      while IFS= read -r entry; do
        case $entry in
          ./accounts/*/account.json|./accounts/*/*.key)
            complete_file "$LEGO_STORE/${entry#./}" ||
              fail "The backup contains ACME account files missing from $LEGO_STORE. Preserve the current store elsewhere, then rerun registration with the backed-up account settings to restore it."
            ;;
        esac
      done <<<"$backup_entries"
      new_account=1
    fi
  elif [[ -n ${BACKUP_FILE:-} && -f $BACKUP_FILE ]]; then
    restore_store
  elif [[ $operation == register || $legacy == 1 ]]; then
    new_account=1
  else
    fail 'No lego account state was found. Run register.sh for initial setup or check the backup location.'
  fi
}

register_account() {
  local path=$LEGO_STORE destination="$LEGO_STORE/$account_dir"
  stage='ACME account registration'
  if (( new_account )); then
    # A failed first registration can leave account files that lego tries to recover on retry.
    mkdir -p -- "${LEGO_STORE%/*}/"
    registration_tmp=$(mktemp -d "${LEGO_STORE%/*}/.lego-register.XXXXXX")
    path=$registration_tmp
    printf '%s: registering the configured ACME account at %s.\n' "$operation" "$destination"
  fi
  if "$LEGO_BIN" accounts register --path "$path" "${lego_options[@]}" --http-timeout 30 </dev/null; then
    validate_store "$path"
  else
    fail 'lego accounts register failed. See the job output above for details.' "$?"
  fi
  if (( new_account )); then
    # Publish just the new account so other accounts and certificates stay in place.
    mkdir -p -- "${destination%/*}"
    if [[ -d $destination ]]; then
      rmdir -- "$destination"
    fi
    mv -- "$registration_tmp/$account_dir" "$destination"
  fi
}

backup_store() {
  [[ -n ${BACKUP_FILE:-} ]] || return 0
  local unsupported
  stage='storage backup'
  validate_store "$LEGO_STORE"
  unsupported=$(find "$LEGO_STORE" ! -type f ! -type d -print)
  [[ -z $unsupported ]] || fail 'The lego store contains links or special files that cannot be backed up.'
  backup_tmp=$(mktemp "${BACKUP_FILE%/*}/.lego-backup.XXXXXX")
  tar -czf "$backup_tmp" -C "$LEGO_STORE" .
  mv -f -- "$backup_tmp" "$BACKUP_FILE"
  backup_tmp=
}
