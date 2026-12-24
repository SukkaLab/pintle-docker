FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS pintle-builder

ARG PINTLE_REPO=https://github.com/PeronGH/pintle.git
ARG PINTLE_REF=a2dd143
ARG TARGETOS
ARG TARGETARCH

RUN apk add --no-cache git \
  && git clone "${PINTLE_REPO}" /src \
  && cd /src \
  && git checkout "${PINTLE_REF}" \
  && CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
     go build -trimpath -ldflags="-s -w -buildid=" -o /pintle .

FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS sing-box-builder

ARG SING_BOX_VERSION=v1.14.10
ARG SING_BOX_TAGS=with_gvisor,with_tailscale,with_cloudflared,http2legacy,badlinkname,tfogo_checklinkname0
ARG TARGETOS
ARG TARGETARCH

RUN apk add --no-cache git \
  && git clone --depth 1 --branch "${SING_BOX_VERSION}" https://github.com/SagerNet/sing-box.git /src \
  && cd /src \
  && LDFLAGS_SHARED="$(cat release/LDFLAGS)" \
  && CGO_ENABLED=0 GOOS="${TARGETOS}" GOARCH="${TARGETARCH}" \
     go build -trimpath -tags "${SING_BOX_TAGS}" \
       -ldflags="-X github.com/sagernet/sing-box/constant.Version=${SING_BOX_VERSION#v} ${LDFLAGS_SHARED} -s -w -buildid=" \
       -o /sing-box ./cmd/sing-box

FROM alpine:3.21

LABEL maintainer="SukkaW <https://skk.moe>"

ENV PINTLE_STATE_DIR=/var/lib/pintle
ENV PINTLE_AUTH_FILE=
ENV PINTLE_SERVER=
ENV PINTLE_CORP=
ENV PINTLE_DEVICE_ID=
ENV PINTLE_SOURCE_ID=
ENV PINTLE_LOGIN_TIMEOUT=
ENV PINTLE_FORCE_LOGIN=
ENV PINTLE_PROXY=
ENV PINTLE_VERBOSE=

ENV IA_SERVER=
ENV GA_SERVER=
ENV PA_SERVER=

ENV SS_LISTEN_ADDR=::
ENV SS_CIPHER=2022-blake3-aes-128-gcm
ENV IA_SS_PORT=
ENV IA_SS_CIPHER=
ENV GA_SS_PORT=
ENV GA_SS_CIPHER=
ENV PA_SS_PORT=
ENV PA_SS_CIPHER=

ENV TROJAN_LISTEN_ADDR=127.0.0.1
ENV IA_TROJAN_WS_PATH=
ENV IA_TROJAN_PORT=18081
ENV GA_TROJAN_WS_PATH=
ENV GA_TROJAN_PORT=18082
ENV PA_TROJAN_WS_PATH=
ENV PA_TROJAN_PORT=18083
ENV TROJAN_WS_MAX_EARLY_DATA=
ENV TROJAN_WS_EARLY_DATA_HEADER=

ENV TS_ENABLED=
ENV TS_HOSTNAME=
ENV TS_STATE_DIR=/var/lib/tailscale
ENV TS_CONTROL_URL=
ENV TS_EPHEMERAL=
ENV TS_ADVERTISE_TAGS=
ENV TS_LISTEN_PORT=
ENV TS_ACCEPT_ROUTES=

ENV CF_PROTOCOL=
ENV CF_EDGE_IP_VERSION=
ENV CF_HA_CONNECTIONS=
ENV CF_POST_QUANTUM=
ENV CF_REGION=
ENV CF_DETOUR_GA=false

ENV SING_BOX_LOG_LEVEL=info
ENV SING_BOX_NTP_ENABLED=true
ENV SING_BOX_NTP_SERVER=time.xtracloud.net
ENV SING_BOX_NTP_INTERVAL=20m

VOLUME /var/lib/pintle
VOLUME /var/lib/tailscale

RUN apk add --update --no-cache ca-certificates tzdata jq multirun

COPY --from=pintle-builder /pintle /usr/local/bin/pintle
COPY --from=sing-box-builder /sing-box /usr/local/bin/sing-box
COPY entrypoint.sh /entrypoint.sh
COPY start-pintle.sh /start-pintle.sh
COPY start-sing-box.sh /start-sing-box.sh

RUN chmod +x /entrypoint.sh /start-pintle.sh /start-sing-box.sh

ENTRYPOINT ["/entrypoint.sh"]
