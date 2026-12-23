#!/bin/sh
set -eu

YUNSHU_AUTH_FILE="${YUNSHU_AUTH_FILE:-/etc/yunshu/yunshu-auth.json}"

set -- --auth "${YUNSHU_AUTH_FILE}" listen

if [ -n "${YUNSHU_PROXY:-}" ]; then
  set -- "$@" --proxy "${YUNSHU_PROXY}"
fi

case "$(printf '%s' "${YUNSHU_VERBOSE:-}" | tr '[:upper:]' '[:lower:]')" in
  true|1|yes|on)
    set -- "$@" --verbose
    ;;
esac

while IFS= read -r spec; do
  [ -n "${spec}" ] && set -- "$@" "${spec}"
done < /tmp/yunshu-specs

exec yunshu "$@"
