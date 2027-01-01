#!/bin/sh

set -e

cd "$(dirname "$0")"

VERSION="0.1.0"

docker build -t "carpenter-softworks/sftpserver:${VERSION}" -f docker/Dockerfile .
docker tag "carpenter-softworks/sftpserver:${VERSION}" "carpenter-softworks/sftpserver:latest"
