FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    coreutils \
    net-tools \
    novnc \
    qemu-system-x86 \
    qemu-utils \
    websockify \
    wget \
    && rm -rf /var/lib/apt/lists/* \
    && test -f /usr/share/novnc/vnc.html

RUN mkdir -p /data /iso

COPY start.sh /start.sh
RUN chmod 0755 /start.sh

# The disk is persistent. The ISO can be supplied with a bind mount or a
# named volume mounted at /iso; it is not required after installation.
VOLUME ["/data"]
EXPOSE 6080
STOPSIGNAL SIGTERM
CMD ["/start.sh"]
