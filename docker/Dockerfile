FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

LABEL org.opencontainers.image.title="sftpserver" \
      org.opencontainers.image.description="SFTP server for tests and production, based on OpenSSH" \
      org.opencontainers.image.source="https://github.com/Carpenter-Softworks/sftpserver" \
      org.opencontainers.image.vendor="Carpenter Softworks" \
      org.opencontainers.image.licenses="MIT"

# The account files move aside: sftp-user renders them with the SFTP users into
# a directory of /run/sftpserver and switches the link "current" to it. Until
# then it leads to the untouched files.
# The members of sftpreadonly can only read: sshd_config lets only the others of
# sftpusers write.
# The upgrade brings fixes that are newer than the base image. Versions are not
# pinned: Alpine removes old ones, so a pin would break later builds.
# hadolint ignore=DL3018
RUN apk upgrade --no-cache && \
    apk add --no-cache openssh-server tzdata && \
    addgroup -S sftpusers && \
    addgroup -S sftpreadonly && \
    mkdir -p /usr/share/sftpserver /etc/sftpserver /run/sftpserver && \
    ln -s /usr/share/sftpserver /run/sftpserver/current && \
    for file in passwd shadow group; do \
        mv "/etc/$file" /usr/share/sftpserver/ && \
        ln -s "/run/sftpserver/current/$file" "/etc/$file" || exit 1; \
    done

COPY --chmod=755 bash/entrypoint.sh /entrypoint.sh
COPY --chmod=755 bash/sftp-user.sh /usr/local/bin/sftp-user
COPY --chmod=644 docker/sshd_config docker/sshd_config.production /etc/ssh/

EXPOSE 22

# Looks for the listening socket: a connection would add a line to sshd's log
HEALTHCHECK --interval=10s --timeout=3s --retries=3 --start-period=10s --start-interval=1s \
    CMD ["sh", "-c", "netstat -ltn | grep -q ':22 '"]

ENTRYPOINT ["/entrypoint.sh"]
