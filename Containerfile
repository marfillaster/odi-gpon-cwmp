# Read-only TR-069 client + GPON history dashboard container for RouterOS (arm64),
# paired with an ODI GPON SFP stick running marfillaster/odi-gpon-fw-mod.
#
# Base: docker.io/openwrt/rootfs:armsr-armv8-v25.12.6 root filesystem layer
# (sha256:62acdff424db886448b48b68e40b7f68cc21e816a736049bfcc67aa27b607a7a),
# fetched by build.sh into base/. The upstream manifest declares architecture
# "aarch64_generic", which container builders reject as a FROM base, so the
# verified rootfs tarball is unpacked directly onto scratch.
FROM scratch
ARG VERSION=dev
ARG REVISION=unknown
ARG GPON_TELEMETRY_REVISION=unknown
LABEL org.opencontainers.image.title="odi-gpon-cwmp" \
      org.opencontainers.image.description="Read-only TR-069 client and GPON history dashboard for RouterOS containers (arm64), paired with an ODI GPON SFP stick running odi-gpon-fw-mod" \
      org.opencontainers.image.source="https://github.com/marfillaster/odi-gpon-cwmp" \
      org.opencontainers.image.url="https://github.com/marfillaster/odi-gpon-cwmp" \
      org.opencontainers.image.version="$VERSION" \
      org.opencontainers.image.revision="$REVISION" \
      org.opencontainers.image.base.name="docker.io/openwrt/rootfs:armsr-armv8-v25.12.6" \
      io.github.marfillaster.openwrt-rootfs-layer="sha256:62acdff424db886448b48b68e40b7f68cc21e816a736049bfcc67aa27b607a7a" \
      io.github.marfillaster.gpon-telemetry-revision="$GPON_TELEMETRY_REVISION"
ADD base/rootfs.tar.gz /
RUN mkdir -p /var/lock /var/run /tmp && apk update \
 && apk add ucode ucode-mod-fs ucode-mod-socket ucode-mod-digest ucode-mod-math curl uhttpd \
 && rm -rf /var/cache/apk/* /tmp/*
COPY src/cwmpd.uc /usr/sbin/cwmpd
COPY src/cwmpd-connreq.uc /usr/sbin/cwmpd-connreq
COPY src/entrypoint.sh /entrypoint.sh
COPY bin/gpontelemetry /usr/bin/gpontelemetry
COPY www/ /www/
RUN ln -s /tmp/cwmp /www/tr069 \
 && ln -s /data/gpon /www/gpon \
 && ln -s /data/state.txt /www/state.txt \
 && chmod 755 /usr/sbin/cwmpd /usr/sbin/cwmpd-connreq /entrypoint.sh /usr/bin/gpontelemetry /www/cgi-bin/stick
ENTRYPOINT ["/entrypoint.sh"]
