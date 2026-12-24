#!/bin/sh
set -eu

PINTLE_STATE_DIR="${PINTLE_STATE_DIR:-/var/lib/pintle}"
PINTLE_AUTH_FILE="${PINTLE_AUTH_FILE:-${PINTLE_STATE_DIR}/pintle-auth.json}"

set -- --auth "${PINTLE_AUTH_FILE}" listen

if [ -n "${PINTLE_PROXY:-}" ]; then
  set -- "$@" --proxy "${PINTLE_PROXY}"
fi

case "$(printf '%s' "${PINTLE_VERBOSE:-}" | tr '[:upper:]' '[:lower:]')" in
  true|1|yes|on)
    set -- "$@" --verbose
    ;;
esac

while IFS= read -r spec; do
  [ -n "${spec}" ] && set -- "$@" "${spec}"
done < /tmp/pintle-specs

exec pintle "$@"
