#!/usr/bin/env bash
set -euo pipefail

operation=register
legacy=0
SCRIPT_DIR=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$SCRIPT_DIR/common.sh"

if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then
  printf 'Usage: %s --config /path/to/autorenew.conf\n' "$0"
  exit 0
elif [[ $# != 2 || $1 != --config ]]; then
  fail "Usage: $0 --config /path/to/autorenew.conf"
fi

load_config "$2"
configure_email
configure_common
lock_operation
prepare_store

register_account
backup_store
printf 'ACME account is ready for %s.\n' "$DOMAIN"
