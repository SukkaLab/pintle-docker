# pintle-docker

Run [pintle](https://github.com/PeronGH/pintle) in Docker as a jump server, exposing authenticated Shadowsocks and Trojan WebSocket proxies over Tailscale, Cloudflare Tunnel (Cloudflare CDN), or direct Docker port mapping via `sing-box`.

## Overview

`pintle-docker` runs two processes inside a single Alpine container (`pintle` + `sing-box`):

- On startup, `entrypoint.sh` validates the `sing-box` config and runs `pintle login --no-browser`, which reuses a valid saved session automatically or prints a browser SSO login URL in container logs when no valid session exists (or on `401`).
- `pintle` maintains POP tunnels for the configured lines (`ia`, `ga`, `pa`) and listens on internal container loopback ports (TCP + UDP).
- `sing-box` provides per-line authenticated Shadowsocks (TCP + UDP) and Trojan WebSocket (TCP + UDP) inbounds, and optionally exposes them through its built-in userspace **Tailscale** endpoint (no `NET_ADMIN` or `/dev/net/tun` required) and built-in **Cloudflared** inbound (Cloudflare Zero Trust remote-managed tunnel).
- Routing rules isolate internal loopback ports so Tailscale peers can reach only enabled Shadowsocks and Trojan WebSocket ports, and Cloudflare Tunnel traffic can reach only enabled Trojan WebSocket ports.

## Quick start

```shell
docker run -d \
  --name pintle-docker \
  -v pintle-state:/var/lib/pintle \
  -v tailscale-state:/var/lib/tailscale \
  -e PINTLE_SERVER=https://ztna.example.com:8443 \
  -e PINTLE_CORP=acme \
  -e PA_SS_PORT=11083 \
  -e PA_SS_PASSWORD=replace-with-16-byte-base64-key== \
  -e GA_SS_PORT=11082 \
  -e PA_TROJAN_WS_PATH=/pa \
  -e PA_TROJAN_PASSWORD=my-secret-pa-password \
  -e GA_TROJAN_WS_PATH=/ga \
  -e GA_TROJAN_PASSWORD=my-secret-ga-password \
  -e TS_AUTHKEY=tskey-auth-XXXXX \
  -e TS_HOSTNAME=pintle-proxy \
  -e CF_TUNNEL_TOKEN=eyJ... \
  --restart unless-stopped \
  ghcr.io/sukkalab/pintle-docker:latest
```

On first start (or after a token expires), check `docker logs -f pintle-docker` and open the printed SSO URL in your browser to complete authentication. Once logged in, `pintle-auth.json` is saved into `/var/lib/pintle` and the proxies start automatically.

> Mount a directory or named volume at `/var/lib/pintle` (rather than a single-file bind mount) so `pintle` can atomically write and refresh `pintle-auth.json`. If you already have a valid `pintle-auth.json`, you can still mount it directly (even read-only) via `PINTLE_AUTH_FILE` and omit `PINTLE_SERVER` / `PINTLE_CORP`.
>
> You can also use `docker compose` with [`docker-compose.example.yaml`](./docker-compose.example.yaml).

## Cloudflare Tunnel setup (one tunnel, one domain, multiple paths)

Create a remote-managed tunnel in the Cloudflare Zero Trust dashboard (**Networks → Tunnels**) and pass its connector token to `CF_TUNNEL_TOKEN`.

Under that tunnel's **Public Hostname** tab, add one route per enabled Trojan WebSocket line on the same domain, matching the Path and default origin port printed in container startup logs:

| Line | Public Hostname | Path | Service URL |
| --- | --- | --- | --- |
| `ia` | `pintle.example.com` | `/ia` (your `IA_TROJAN_WS_PATH`) | `http://127.0.0.1:18081` (`IA_TROJAN_PORT`) |
| `ga` | `pintle.example.com` | `/ga` (your `GA_TROJAN_WS_PATH`) | `http://127.0.0.1:18082` (`GA_TROJAN_PORT`) |
| `pa` | `pintle.example.com` | `/pa` (your `PA_TROJAN_WS_PATH`) | `http://127.0.0.1:18083` (`PA_TROJAN_PORT`) |

Cloudflare terminates TLS at the edge (`wss://pintle.example.com/<path>:443`) and forwards plain WebSocket traffic to `sing-box` on `127.0.0.1`. Configure your proxy client with **Trojan + TLS (port 443) + WebSocket** using `pintle.example.com`, the line's path, and the line's password.

## Tailscale state persistence

Mount a persistent volume to `TS_STATE_DIR` (defaults to `/var/lib/tailscale`) so the container keeps the same Tailscale machine identity, MagicDNS hostname, and IP across restarts and avoids creating duplicate nodes. If you prefer stateless nodes without a volume, use a reusable `TS_AUTHKEY` together with `TS_EPHEMERAL=true`.

## Environment variables

At least one listener (`{IA,GA,PA}_SS_PORT` or `{IA,GA,PA}_TROJAN_WS_PATH`) must be set. Only lines with at least one enabled listener open a POP tunnel.

### Pintle

| Variable | Default | Description |
| --- | --- | --- |
| `PINTLE_STATE_DIR` | `/var/lib/pintle` | Directory for persisted `pintle-auth.json` |
| `PINTLE_AUTH_FILE` | `$PINTLE_STATE_DIR/pintle-auth.json` | Custom path to `pintle-auth.json` |
| `PINTLE_SERVER` | _(empty)_ | Control-plane URL for `pintle login` (e.g. `https://ztna.example.com:8443`) |
| `PINTLE_CORP` | _(empty)_ | Enterprise corp code for `pintle login` |
| `PINTLE_DEVICE_ID` | _(auto / reused)_ | Optional device ID UUID for `pintle login` |
| `PINTLE_SOURCE_ID` | _(auto / reused)_ | Optional identity source ID for `pintle login` |
| `PINTLE_LOGIN_TIMEOUT` | `5m` | Maximum wait time for browser SSO completion |
| `PINTLE_FORCE_LOGIN` | `false` | Set `true` to pass `--force` to `pintle login` |
| `IA_SERVER`, `GA_SERVER`, `PA_SERVER` | _(empty)_ | Optional POP server override per line |
| `PINTLE_PROXY` | _(empty)_ | Optional HTTP/SOCKS5 proxy URL to reach POPs |
| `PINTLE_VERBOSE` | _(empty)_ | Set `true` to enable verbose `pintle` logs |

### Shadowsocks

| Variable | Default | Description |
| --- | --- | --- |
| `SS_LISTEN_ADDR` | `::` | Bind address for Shadowsocks listeners (set `127.0.0.1` for Tailscale-only under `--network host`) |
| `SS_CIPHER` | `2022-blake3-aes-128-gcm` | Default Shadowsocks cipher for all lines |
| `{IA,GA,PA}_SS_PORT` | _(empty)_ | Enables Shadowsocks inbound for that line when set |
| `{IA,GA,PA}_SS_CIPHER` | `$SS_CIPHER` | Per-line cipher override |
| `{IA,GA,PA}_SS_PASSWORD` | _(auto-generated)_ | Password/key for that line (auto-generated and logged if omitted) |

### Trojan WebSocket

| Variable | Default | Description |
| --- | --- | --- |
| `TROJAN_LISTEN_ADDR` | `127.0.0.1` | Bind address for Trojan WS listeners (loopback-only by default, reachable via Cloudflare Tunnel / Tailscale) |
| `{IA,GA,PA}_TROJAN_WS_PATH` | _(empty)_ | Enables Trojan WS inbound for that line when set (e.g. `/pa`) |
| `{IA,GA,PA}_TROJAN_PASSWORD` | _(auto-generated)_ | Password for that line (auto-generated and logged if omitted) |
| `IA_TROJAN_PORT` | `18081` | Trojan WS listen port for `ia` |
| `GA_TROJAN_PORT` | `18082` | Trojan WS listen port for `ga` |
| `PA_TROJAN_PORT` | `18083` | Trojan WS listen port for `pa` |
| `TROJAN_WS_MAX_EARLY_DATA` | _(empty)_ | Optional WebSocket early data size |
| `TROJAN_WS_EARLY_DATA_HEADER` | _(empty)_ | Optional WebSocket early data header name (e.g. `Sec-WebSocket-Protocol`) |

### Tailscale

| Variable | Default | Description |
| --- | --- | --- |
| `TS_AUTHKEY` | _(empty)_ | Tailscale / Headscale auth key (enables Tailscale endpoint) |
| `TS_ENABLED` | _(empty)_ | Set `true` to enable Tailscale without `TS_AUTHKEY` (interactive login or existing persisted state) |
| `TS_HOSTNAME` | _(container hostname)_ | Tailscale node hostname |
| `TS_STATE_DIR` | `/var/lib/tailscale` | Directory for persisted Tailscale state |
| `TS_CONTROL_URL` | _(Tailscale default)_ | Custom coordination server URL (e.g. Headscale) |
| `TS_EPHEMERAL` | `false` | Register as an ephemeral node |
| `TS_ADVERTISE_TAGS` | _(empty)_ | Comma-separated ACL tags (e.g. `tag:proxy`) |
| `TS_LISTEN_PORT` | _(auto)_ | UDP port for WireGuard peer traffic |
| `TS_ACCEPT_ROUTES` | `false` | Accept subnet routes advertised by other tailnet nodes |

### Cloudflare Tunnel & `sing-box`

| Variable | Default | Description |
| --- | --- | --- |
| `CF_TUNNEL_TOKEN` | _(empty)_ | Cloudflare Zero Trust remote-managed tunnel token (enables `cloudflared` inbound) |
| `CF_PROTOCOL` | _(auto)_ | Edge transport protocol (`quic` or `http2`; defaults to `http2` when `CF_DETOUR_GA=true` to avoid QUIC-over-TCP through Pintle) |
| `CF_EDGE_IP_VERSION` | _(auto)_ | Edge IP version (`0`, `4`, or `6`) |
| `CF_HA_CONNECTIONS` | _(default)_ | Number of HA edge connections |
| `CF_POST_QUANTUM` | `false` | Enable post-quantum key exchange |
| `CF_REGION` | _(empty)_ | Cloudflare edge region selector |
| `CF_DETOUR_GA` | `false` | Detour `cloudflared` control & edge connections through Pintle's `ga` line (starts an internal `ga` tunnel automatically even if no GA proxy listener is configured, and defaults `CF_PROTOCOL` to `http2` since Pintle tunnels are TCP-based) |
| `SING_BOX_LOG_LEVEL` | `info` | `sing-box` log level (`trace`, `debug`, `info`, `warn`, `error`) |
| `SING_BOX_NTP_ENABLED` | `true` | Enable `sing-box` built-in NTP client (keeps clock accurate for AEAD-2022 Shadowsocks) |
| `SING_BOX_NTP_SERVER` | `time.xtracloud.net` | NTP server hostname |
| `SING_BOX_NTP_INTERVAL` | `20m` | NTP sync interval |

## Build image from source

```shell
# Single platform (current arch)
docker build -t pintle-docker .

# Multi-arch
docker buildx build --platform linux/amd64,linux/arm64 -t pintle-docker .
```

## License

[Apache License 2.0](./LICENSE)
