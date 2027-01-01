# Carpenter SFTP Server

A small SFTP server in a container, for integration tests. It runs OpenSSH on
Alpine Linux with one password-authenticated user, who is confined to their own
directory and has no shell access.

> **For testing only.** Failed logins are not rate-limited, so that tests with
> wrong passwords don't lock out other clients. Don't expose it to an untrusted
> network.

## Quick start

You need Docker with the Compose plugin, and `make` to build the image. Run
these from the repository root:

```bash
make build
cp deploy/.env.example deploy/.env    # then set a password in deploy/.env
VERSION=dev docker compose -f deploy/compose.yml up -d
```

Connect with the username and password from `deploy/.env`:

```bash
sftp -P 2222 carpenter@localhost
```

You land in `/`, which is read-only. Upload into `data/`:

```text
sftp> put report.csv data/
```

## Configuration

Set these in `deploy/.env`:

| Variable                  | Default        | Description                                 |
| ------------------------- | -------------- | ------------------------------------------- |
| `CARPENTER_SFTP_PASSWORD` | none, required | Login password                              |
| `CARPENTER_SFTP_USER`     | `carpenter`    | Login username                              |
| `CARPENTER_SFTP_UID`      | `1000`         | User ID that owns uploaded files            |
| `CARPENTER_SFTP_GID`      | `1000`         | Group ID that owns uploaded files           |
| `CARPENTER_SFTP_TIMEZONE` | `UTC`          | Container timezone, such as `Europe/Berlin` |
| `VERSION`                 | `latest`       | Image tag to run; `make build` makes `dev`  |

The image's own users, such as `root`, and their user IDs are refused.

Put the password in single quotes. Otherwise Compose treats `$` as the start of
a variable and cuts the password short.

Run `docker compose -f deploy/compose.yml up -d` again to apply changes, with
`VERSION=dev` in front or in `deploy/.env`.

## Connecting

| From                                        | Address          |
| ------------------------------------------- | ---------------- |
| The host                                    | `localhost:2222` |
| Another service in the same Compose network | `sftpserver:22`  |

Port 2222 is published on `127.0.0.1` only. To accept connections from other
machines, change the port mapping in `deploy/compose.yml` to `2222:22`.

## Stored data

| Volume           | Path in the container | Contents                                |
| ---------------- | --------------------- | --------------------------------------- |
| `sftp-data`      | `/home/<user>/data`   | Uploaded files                          |
| `sftp-host-keys` | `/etc/ssh/keys`       | SSH host keys, generated on first start |

At every start, everything in `data` is given to the configured user and group
ID. Keep that in mind when you mount a folder of the host there.

Both volumes survive restarts and upgrades. To start over with no files and new
host keys:

```bash
docker compose -f deploy/compose.yml down -v
```

SSH clients will then warn that the host key has changed. Remove the old entry
with:

```bash
ssh-keygen -R '[localhost]:2222'
```

## Running without Compose

Only the password is required. The variables above work here too, except that
the timezone is set with `TZ`:

```bash
docker run -d --name sftpserver \
  -p 127.0.0.1:2222:22 \
  -e CARPENTER_SFTP_PASSWORD='changeit' \
  ghcr.io/carpenter-softworks/sftpserver:dev
```

Without volumes, files and host keys are lost when the container is removed.
`deploy/compose.yml` also takes every capability from the container that the
server does not need; `docker run` leaves it Docker's defaults.

## Troubleshooting

Check the container's health and logs:

```bash
docker compose -f deploy/compose.yml ps
docker compose -f deploy/compose.yml logs sftpserver
```

The health check only confirms that the SSH port is open, not that a login
works.
