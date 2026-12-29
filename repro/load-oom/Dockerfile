FROM eclipse-temurin:17-jdk-jammy

RUN apt-get update && apt-get install -y --no-install-recommends \
      git curl openssl nginx ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY repro-entrypoint.sh /usr/local/bin/repro-entrypoint.sh
COPY nginx-repro.conf /etc/nginx/nginx-repro.conf
COPY project/ /opt/project-template/

ENTRYPOINT ["/usr/local/bin/repro-entrypoint.sh"]