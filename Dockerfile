# Pinned base image (tag + digest). Bump deliberately, not via :latest.
FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

# busybox (in the base image) provides crond and wget; util-linux flock adds lock timeouts.
RUN apk add --no-cache bash ca-certificates docker-cli flock rclone restic tzdata

COPY backup.sh /backup.sh
RUN chmod 755 /backup.sh

# Healthy while crond is running (PID 1).
HEALTHCHECK --interval=5m --timeout=10s --start-period=30m \
  CMD pgrep -x crond >/dev/null || pgrep -f "/backup.sh" >/dev/null || exit 1

ENTRYPOINT ["/backup.sh"]
