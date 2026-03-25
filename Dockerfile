FROM debian:bookworm-slim

RUN sed -i 's|http://deb.debian.org/debian|http://mirrors.tencent.com/debian|g; s|http://security.debian.org/debian-security|http://mirrors.tencent.com/debian-security|g' /etc/apt/sources.list.d/debian.sources \
  && apt-get update \
  && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    netcat-openbsd \
    openssh-client \
    openssl \
    tini \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY monitor.sh README.md .monitor.remote.env.example .monitor.reverse-ssh.env.example .reverse-tunnel.env.example /app/
COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

RUN chmod +x /app/monitor.sh /usr/local/bin/docker-entrypoint.sh \
  && mkdir -p /app/runtime /app/ssh

ENV ENV_FILE=/app/.monitor.remote.env

ENTRYPOINT ["/usr/bin/tini", "--", "docker-entrypoint.sh"]
CMD ["start"]
