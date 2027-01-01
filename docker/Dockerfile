FROM alpine:3.25.1@sha256:4982316723c1242097cdb63f1362899011d8f95168da8a619a774453b7d9e1c1

COPY bash/entrypoint.sh .

RUN apk add --no-cache openssh-server tzdata && \
    chmod +x /entrypoint.sh
 
EXPOSE 22

ENTRYPOINT ["/entrypoint.sh"]

HEALTHCHECK --interval=10s --timeout=3s --retries=3 --start-period=10s \
    CMD nc -z 127.0.0.1 22 || exit 1
