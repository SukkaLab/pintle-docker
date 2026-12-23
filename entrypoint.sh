#!/bin/sh
set -eu

is_true() {
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    true|1|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

is_valid_port() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

is_uint() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

normalize_ws_path() {
  case "$1" in
    /*) printf '%s' "$1" ;;
    *) printf '/%s' "$1" ;;
  esac
}

loopback_target_for_listen_addr() {
  case "$1" in
    ""|"::"|"[::]"|"0.0.0.0"|"127.0.0.1") printf '127.0.0.1' ;;
    "::1"|"[::1]") printf '::1' ;;
    *) printf '%s' "$1" ;;
  esac
}

generate_ss_password() {
  case "$1" in
    2022-blake3-aes-128-gcm)
      sing-box generate rand --base64 16
      ;;
    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305)
      sing-box generate rand --base64 32
      ;;
    none)
      printf ''
      ;;
    *)
      sing-box generate rand --base64 16
      ;;
  esac
}

USED_PORTS=" "
port_is_used() {
  case "${USED_PORTS}" in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

claim_port() {
  if port_is_used "$1"; then
    echo "ERROR: Port $1 is configured more than once" >&2
    exit 1
  fi
  USED_PORTS="${USED_PORTS}$1 "
}

NEXT_INTERNAL_PORT=39100
alloc_internal_port() {
  while port_is_used "${NEXT_INTERNAL_PORT}"; do
    NEXT_INTERNAL_PORT=$((NEXT_INTERNAL_PORT + 1))
    if [ "${NEXT_INTERNAL_PORT}" -gt 65535 ]; then
      echo "ERROR: Failed to allocate internal loopback port for yunshu" >&2
      exit 1
    fi
  done
  ALLOCATED_PORT="${NEXT_INTERNAL_PORT}"
  USED_PORTS="${USED_PORTS}${ALLOCATED_PORT} "
  NEXT_INTERNAL_PORT=$((NEXT_INTERNAL_PORT + 1))
}

run_yunshu_login() {
  set -- --auth "${YUNSHU_AUTH_FILE}" login --no-browser

  if [ -n "${YUNSHU_SERVER:-}" ]; then
    set -- "$@" --server "${YUNSHU_SERVER}"
  fi
  if [ -n "${YUNSHU_CORP:-}" ]; then
    set -- "$@" --corp "${YUNSHU_CORP}"
  fi
  if [ -n "${YUNSHU_DEVICE_ID:-}" ]; then
    set -- "$@" --device-id "${YUNSHU_DEVICE_ID}"
  fi
  if [ -n "${YUNSHU_SOURCE_ID:-}" ]; then
    set -- "$@" --source-id "${YUNSHU_SOURCE_ID}"
  fi
  if [ -n "${YUNSHU_LOGIN_TIMEOUT:-}" ]; then
    set -- "$@" --timeout "${YUNSHU_LOGIN_TIMEOUT}"
  fi
  if is_true "${YUNSHU_FORCE_LOGIN:-}"; then
    set -- "$@" --force
  fi

  yunshu "$@"
}

launch() {
  YUNSHU_STATE_DIR="${YUNSHU_STATE_DIR:-/var/lib/yunshu}"
  YUNSHU_AUTH_FILE="${YUNSHU_AUTH_FILE:-${YUNSHU_STATE_DIR}/yunshu-auth.json}"
  export YUNSHU_STATE_DIR YUNSHU_AUTH_FILE

  if [ -f "${YUNSHU_AUTH_FILE}" ]; then
    if [ ! -r "${YUNSHU_AUTH_FILE}" ]; then
      echo "ERROR: Yunshu auth file exists but is not readable at ${YUNSHU_AUTH_FILE}" >&2
      exit 1
    fi
  elif [ -z "${YUNSHU_SERVER:-}" ] || [ -z "${YUNSHU_CORP:-}" ]; then
    echo "ERROR: No existing auth file at ${YUNSHU_AUTH_FILE} and YUNSHU_SERVER / YUNSHU_CORP are not both set" >&2
    echo "Set YUNSHU_SERVER and YUNSHU_CORP (with a persistent volume at ${YUNSHU_STATE_DIR}) for built-in browser SSO login, or mount an existing yunshu-auth.json." >&2
    exit 1
  fi

  SS_LISTEN_ADDR="${SS_LISTEN_ADDR:-::}"
  SS_CIPHER="${SS_CIPHER:-2022-blake3-aes-128-gcm}"
  TROJAN_LISTEN_ADDR="${TROJAN_LISTEN_ADDR:-127.0.0.1}"
  SING_BOX_LOG_LEVEL="${SING_BOX_LOG_LEVEL:-info}"

  # First pass: validate and claim all user-configured ports so internal yunshu ports never collide.
  CONFIGURED_LISTENERS=0
  for LINE in IA GA PA; do
    eval "ss_port=\${${LINE}_SS_PORT:-}"
    eval "trojan_path=\${${LINE}_TROJAN_WS_PATH:-}"
    eval "trojan_port=\${${LINE}_TROJAN_PORT:-}"

    if [ -n "${ss_port}" ]; then
      if ! is_valid_port "${ss_port}"; then
        echo "ERROR: Invalid ${LINE}_SS_PORT: ${ss_port}" >&2
        exit 1
      fi
      claim_port "${ss_port}"
      CONFIGURED_LISTENERS=$((CONFIGURED_LISTENERS + 1))
    fi

    if [ -n "${trojan_path}" ]; then
      if [ -z "${trojan_port}" ]; then
        case "${LINE}" in
          IA) trojan_port=18081 ;;
          GA) trojan_port=18082 ;;
          PA) trojan_port=18083 ;;
        esac
      fi
      if ! is_valid_port "${trojan_port}"; then
        echo "ERROR: Invalid ${LINE}_TROJAN_PORT: ${trojan_port}" >&2
        exit 1
      fi
      claim_port "${trojan_port}"
      CONFIGURED_LISTENERS=$((CONFIGURED_LISTENERS + 1))
    fi
  done

  if [ "${CONFIGURED_LISTENERS}" -eq 0 ]; then
    echo "ERROR: At least one Shadowsocks (*_SS_PORT) or Trojan WebSocket (*_TROJAN_WS_PATH) listener must be configured" >&2
    exit 1
  fi

  : > /tmp/yunshu-specs
  : > /tmp/startup-summary.txt
  INBOUNDS='[]'
  ENDPOINTS='[]'
  OUTBOUNDS='[{"type":"direct","tag":"direct"}]'
  RULES='[]'
  SS_PORTS_JSON='[]'
  TROJAN_PORTS_JSON='[]'

  {
    echo "============================================"
    echo "  yunshu-docker"
    echo "  auth file: ${YUNSHU_AUTH_FILE}"
  } >> /tmp/startup-summary.txt

  for LINE in IA GA PA; do
    line="$(printf '%s' "${LINE}" | tr '[:upper:]' '[:lower:]')"
    eval "ss_port=\${${LINE}_SS_PORT:-}"
    eval "ss_cipher=\${${LINE}_SS_CIPHER:-}"
    eval "ss_password=\${${LINE}_SS_PASSWORD:-}"
    eval "trojan_path=\${${LINE}_TROJAN_WS_PATH:-}"
    eval "trojan_password=\${${LINE}_TROJAN_PASSWORD:-}"
    eval "trojan_port=\${${LINE}_TROJAN_PORT:-}"
    eval "pop_server=\${${LINE}_SERVER:-}"

    if [ -z "${ss_port}" ] && [ -z "${trojan_path}" ]; then
      continue
    fi

    alloc_internal_port
    yunshu_port="${ALLOCATED_PORT}"

    if [ -n "${pop_server}" ]; then
      printf '%s=%s@%s\n' "${yunshu_port}" "${line}" "${pop_server}" >> /tmp/yunshu-specs
      echo "  [line:${line}] POP override: ${pop_server}" >> /tmp/startup-summary.txt
    else
      printf '%s=%s\n' "${yunshu_port}" "${line}" >> /tmp/yunshu-specs
      echo "  [line:${line}] POP: auto (fastest TLS)" >> /tmp/startup-summary.txt
    fi

    OUTBOUNDS="$(printf '%s' "${OUTBOUNDS}" | jq \
      --arg tag "yunshu-${line}" \
      --argjson port "${yunshu_port}" \
      '. + [{
        type: "socks",
        tag: $tag,
        server: "127.0.0.1",
        server_port: $port,
        version: "5",
        network: "tcp"
      }]')"

    LINE_INBOUND_TAGS='[]'

    if [ -n "${ss_port}" ]; then
      ss_cipher="${ss_cipher:-${SS_CIPHER}}"
      if [ -z "${ss_password}" ] && [ "${ss_cipher}" != "none" ]; then
        ss_password="$(generate_ss_password "${ss_cipher}")"
      fi

      INBOUNDS="$(printf '%s' "${INBOUNDS}" | jq \
        --arg tag "ss-${line}" \
        --arg listen "${SS_LISTEN_ADDR}" \
        --argjson port "${ss_port}" \
        --arg method "${ss_cipher}" \
        --arg password "${ss_password}" \
        '. + [{
          type: "shadowsocks",
          tag: $tag,
          listen: $listen,
          listen_port: $port,
          network: "tcp",
          method: $method,
          password: $password
        }]')"

      LINE_INBOUND_TAGS="$(printf '%s' "${LINE_INBOUND_TAGS}" | jq --arg tag "ss-${line}" '. + [$tag]')"
      SS_PORTS_JSON="$(printf '%s' "${SS_PORTS_JSON}" | jq --argjson port "${ss_port}" '. + [$port]')"

      {
        echo "    shadowsocks listening on ${SS_LISTEN_ADDR}:${ss_port}"
        echo "      cipher:   ${ss_cipher}"
        echo "      password: ${ss_password}"
      } >> /tmp/startup-summary.txt
    fi

    if [ -n "${trojan_path}" ]; then
      if [ -z "${trojan_port}" ]; then
        case "${LINE}" in
          IA) trojan_port=18081 ;;
          GA) trojan_port=18082 ;;
          PA) trojan_port=18083 ;;
        esac
      fi
      trojan_path="$(normalize_ws_path "${trojan_path}")"
      if [ -z "${trojan_password}" ]; then
        trojan_password="$(sing-box generate rand --base64 16)"
      fi

      TRANSPORT="$(jq -n --arg path "${trojan_path}" '{type: "ws", path: $path}')"
      if [ -n "${TROJAN_WS_MAX_EARLY_DATA:-}" ]; then
        if ! is_uint "${TROJAN_WS_MAX_EARLY_DATA}"; then
          echo "ERROR: Invalid TROJAN_WS_MAX_EARLY_DATA: ${TROJAN_WS_MAX_EARLY_DATA}" >&2
          exit 1
        fi
        TRANSPORT="$(printf '%s' "${TRANSPORT}" | jq --argjson ed "${TROJAN_WS_MAX_EARLY_DATA}" '. + {max_early_data: $ed}')"
      fi
      if [ -n "${TROJAN_WS_EARLY_DATA_HEADER:-}" ]; then
        TRANSPORT="$(printf '%s' "${TRANSPORT}" | jq --arg hdr "${TROJAN_WS_EARLY_DATA_HEADER}" '. + {early_data_header_name: $hdr}')"
      fi

      INBOUNDS="$(printf '%s' "${INBOUNDS}" | jq \
        --arg tag "trojan-ws-${line}" \
        --arg listen "${TROJAN_LISTEN_ADDR}" \
        --argjson port "${trojan_port}" \
        --arg user "${line}" \
        --arg password "${trojan_password}" \
        --argjson transport "${TRANSPORT}" \
        '. + [{
          type: "trojan",
          tag: $tag,
          listen: $listen,
          listen_port: $port,
          users: [{name: $user, password: $password}],
          transport: $transport
        }]')"

      LINE_INBOUND_TAGS="$(printf '%s' "${LINE_INBOUND_TAGS}" | jq --arg tag "trojan-ws-${line}" '. + [$tag]')"
      TROJAN_PORTS_JSON="$(printf '%s' "${TROJAN_PORTS_JSON}" | jq --argjson port "${trojan_port}" '. + [$port]')"

      {
        echo "    trojan-ws listening on ${TROJAN_LISTEN_ADDR}:${trojan_port}"
        echo "      path:     ${trojan_path}"
        echo "      password: ${trojan_password}"
        echo "      cf origin: http://127.0.0.1:${trojan_port}"
      } >> /tmp/startup-summary.txt
    fi

    # yunshu's local SOCKS5 server is TCP-only; reject UDP explicitly so clients fail fast.
    RULES="$(printf '%s' "${RULES}" | jq \
      --argjson inbounds "${LINE_INBOUND_TAGS}" \
      --arg outbound "yunshu-${line}" \
      '. + [
        {inbound: $inbounds, network: "udp", action: "reject"},
        {inbound: $inbounds, action: "route", outbound: $outbound}
      ]')"
  done

  SS_LOOPBACK_TARGET="$(loopback_target_for_listen_addr "${SS_LISTEN_ADDR}")"
  TROJAN_LOOPBACK_TARGET="$(loopback_target_for_listen_addr "${TROJAN_LISTEN_ADDR}")"

  if [ -n "${TS_AUTHKEY:-}" ] || is_true "${TS_ENABLED:-}"; then
    TS_STATE_DIR="${TS_STATE_DIR:-/var/lib/tailscale}"
    TS_EP="$(jq -n --arg state_dir "${TS_STATE_DIR}" '{
      type: "tailscale",
      tag: "ts-ep",
      state_directory: $state_dir
    }')"

    if [ -n "${TS_AUTHKEY:-}" ]; then
      TS_EP="$(printf '%s' "${TS_EP}" | jq --arg v "${TS_AUTHKEY}" '. + {auth_key: $v}')"
    fi
    if [ -n "${TS_HOSTNAME:-}" ]; then
      TS_EP="$(printf '%s' "${TS_EP}" | jq --arg v "${TS_HOSTNAME}" '. + {hostname: $v}')"
    fi
    if [ -n "${TS_CONTROL_URL:-}" ]; then
      TS_EP="$(printf '%s' "${TS_EP}" | jq --arg v "${TS_CONTROL_URL}" '. + {control_url: $v}')"
    fi
    if is_true "${TS_EPHEMERAL:-}"; then
      TS_EP="$(printf '%s' "${TS_EP}" | jq '. + {ephemeral: true}')"
    fi
    if is_true "${TS_ACCEPT_ROUTES:-}"; then
      TS_EP="$(printf '%s' "${TS_EP}" | jq '. + {accept_routes: true}')"
    fi
    if [ -n "${TS_LISTEN_PORT:-}" ]; then
      if ! is_valid_port "${TS_LISTEN_PORT}"; then
        echo "ERROR: Invalid TS_LISTEN_PORT: ${TS_LISTEN_PORT}" >&2
        exit 1
      fi
      TS_EP="$(printf '%s' "${TS_EP}" | jq --argjson v "${TS_LISTEN_PORT}" '. + {listen_port: $v}')"
    fi
    if [ -n "${TS_ADVERTISE_TAGS:-}" ]; then
      TS_EP="$(printf '%s' "${TS_EP}" | jq --arg v "${TS_ADVERTISE_TAGS}" \
        '. + {advertise_tags: ($v | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)))}')"
    fi

    ENDPOINTS="$(printf '%s' "${ENDPOINTS}" | jq --argjson ep "${TS_EP}" '. + [$ep]')"

    # Allow tailnet peers to reach only configured Shadowsocks and Trojan WS ports (never yunshu's internal loopback ports).
    if [ "$(printf '%s' "${SS_PORTS_JSON}" | jq 'length')" -gt 0 ]; then
      RULES="$(printf '%s' "${RULES}" | jq \
        --argjson ports "${SS_PORTS_JSON}" \
        --arg target "${SS_LOOPBACK_TARGET}" \
        '. + [{
          inbound: ["ts-ep"],
          ip_cidr: ["127.0.0.1/32", "::1/128"],
          port: $ports,
          action: "route",
          outbound: "direct",
          override_address: $target
        }]')"
    fi
    if [ "$(printf '%s' "${TROJAN_PORTS_JSON}" | jq 'length')" -gt 0 ]; then
      RULES="$(printf '%s' "${RULES}" | jq \
        --argjson ports "${TROJAN_PORTS_JSON}" \
        --arg target "${TROJAN_LOOPBACK_TARGET}" \
        '. + [{
          inbound: ["ts-ep"],
          ip_cidr: ["127.0.0.1/32", "::1/128"],
          port: $ports,
          action: "route",
          outbound: "direct",
          override_address: $target
        }]')"
    fi
    RULES="$(printf '%s' "${RULES}" | jq '. + [{inbound: ["ts-ep"], action: "reject"}]')"

    echo "  [tailscale] enabled (state: ${TS_STATE_DIR}${TS_HOSTNAME:+, hostname: ${TS_HOSTNAME}})" >> /tmp/startup-summary.txt
  else
    echo "  [tailscale] disabled" >> /tmp/startup-summary.txt
  fi

  if [ -n "${CF_TUNNEL_TOKEN:-}" ]; then
    CF_IN="$(jq -n --arg token "${CF_TUNNEL_TOKEN}" '{
      type: "cloudflared",
      tag: "cf-in",
      token: $token
    }')"

    if [ -n "${CF_PROTOCOL:-}" ]; then
      CF_IN="$(printf '%s' "${CF_IN}" | jq --arg v "${CF_PROTOCOL}" '. + {protocol: $v}')"
    fi
    if [ -n "${CF_EDGE_IP_VERSION:-}" ]; then
      case "${CF_EDGE_IP_VERSION}" in
        0|4|6) ;;
        *)
          echo "ERROR: Invalid CF_EDGE_IP_VERSION: ${CF_EDGE_IP_VERSION} (expected 0, 4, or 6)" >&2
          exit 1
          ;;
      esac
      CF_IN="$(printf '%s' "${CF_IN}" | jq --argjson v "${CF_EDGE_IP_VERSION}" '. + {edge_ip_version: $v}')"
    fi
    if [ -n "${CF_HA_CONNECTIONS:-}" ]; then
      if ! is_uint "${CF_HA_CONNECTIONS}"; then
        echo "ERROR: Invalid CF_HA_CONNECTIONS: ${CF_HA_CONNECTIONS}" >&2
        exit 1
      fi
      CF_IN="$(printf '%s' "${CF_IN}" | jq --argjson v "${CF_HA_CONNECTIONS}" '. + {ha_connections: $v}')"
    fi
    if is_true "${CF_POST_QUANTUM:-}"; then
      CF_IN="$(printf '%s' "${CF_IN}" | jq '. + {post_quantum: true}')"
    fi
    if [ -n "${CF_REGION:-}" ]; then
      CF_IN="$(printf '%s' "${CF_IN}" | jq --arg v "${CF_REGION}" '. + {region: $v}')"
    fi

    INBOUNDS="$(printf '%s' "${INBOUNDS}" | jq --argjson cf "${CF_IN}" '. + [$cf]')"

    # Allow Cloudflare Tunnel traffic only to configured Trojan WS ports.
    if [ "$(printf '%s' "${TROJAN_PORTS_JSON}" | jq 'length')" -gt 0 ]; then
      RULES="$(printf '%s' "${RULES}" | jq \
        --argjson ports "${TROJAN_PORTS_JSON}" \
        --arg target "${TROJAN_LOOPBACK_TARGET}" \
        '. + [{
          inbound: ["cf-in"],
          port: $ports,
          action: "route",
          outbound: "direct",
          override_address: $target
        }]')"
      echo "  [cloudflared] enabled" >> /tmp/startup-summary.txt
    else
      echo "  [cloudflared] WARNING: CF_TUNNEL_TOKEN is set, but no Trojan WebSocket listener is enabled; all tunnel traffic will be rejected" >&2
    fi
    RULES="$(printf '%s' "${RULES}" | jq '. + [{inbound: ["cf-in"], action: "reject"}]')"
  else
    echo "  [cloudflared] disabled" >> /tmp/startup-summary.txt
  fi

  RULES="$(printf '%s' "${RULES}" | jq '. + [{action: "reject"}]')"

  jq -n \
    --arg log_level "${SING_BOX_LOG_LEVEL}" \
    --argjson inbounds "${INBOUNDS}" \
    --argjson endpoints "${ENDPOINTS}" \
    --argjson outbounds "${OUTBOUNDS}" \
    --argjson rules "${RULES}" \
    '{
      log: {
        level: $log_level,
        timestamp: true
      },
      dns: {
        servers: [
          {
            type: "local",
            tag: "local-dns"
          }
        ]
      },
      inbounds: $inbounds,
      endpoints: $endpoints,
      outbounds: $outbounds,
      route: {
        default_domain_resolver: "local-dns",
        rules: $rules
      }
    }' > /tmp/sing-box.json

  sing-box check -c /tmp/sing-box.json

  # Validate/reuse existing session or run browser SSO before starting proxies.
  run_yunshu_login

  cat /tmp/startup-summary.txt
  echo "============================================"

  # multirun handles PID 1, signal forwarding, zombie reaping,
  # and kills all children when any one exits.
  exec multirun /start-yunshu.sh /start-sing-box.sh
}

if [ -z "$*" ]; then
  launch
else
  exec "$@"
fi
