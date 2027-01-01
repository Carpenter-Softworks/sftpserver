# Carpenter SFTP Server

A small SFTP server in a container, for integration tests. It runs OpenSSH on
Alpine Linux with one password-authenticated user, who is confined to their own
directory and has no shell access.

> **For testing only.** Failed logins are not rate-limited, so that tests with
> wrong passwords don't lock out other clients. Don't expose it to an untrusted
> network.

## Quick start

```bash
docker run -d --name sftpserver \
  -p 127.0.0.1:2222:22 \
  -e CARPENTER_SFTP_PASSWORD='changeit' \
  ghcr.io/carpenter-softworks/sftpserver:1
```

Connect with the password from above:

```bash
sftp -P 2222 carpenter@localhost
```

You land in `/`, which is read-only. Upload into `data/`:

```text
sftp> put report.csv data/
```

Without volumes, files and host keys are lost when the container is removed. To
keep them, use [Compose](#compose) or mount the paths under [Stored
data](#stored-data).

## Configuration

| Variable                  | Default        | Description                       |
| ------------------------- | -------------- | --------------------------------- |
| `CARPENTER_SFTP_PASSWORD` | none, required | Login password                    |
| `CARPENTER_SFTP_USER`     | `carpenter`    | Login username                    |
| `CARPENTER_SFTP_UID`      | `1000`         | User ID that owns uploaded files  |
| `CARPENTER_SFTP_GID`      | `1000`         | Group ID that owns uploaded files |
| `TZ`                      | `UTC`          | Timezone, such as `Europe/Berlin` |

The image's own users, such as `root`, and their user IDs are refused.

## In tests

The container is healthy about a second after its start, as soon as sshd
listens. Wait for that instead of sleeping.

### GitHub Actions

A service container is healthy before the first step runs:

```yaml
jobs:
  test:
    runs-on: ubuntu-latest
    services:
      sftp:
        image: ghcr.io/carpenter-softworks/sftpserver:1
        env:
          CARPENTER_SFTP_PASSWORD: changeit
        ports:
          - 2222:22
    steps:
      - run: ./run-tests.sh # reaches the server on localhost:2222
```

### Testcontainers

In Java:

```java
var sftp = new GenericContainer<>("ghcr.io/carpenter-softworks/sftpserver:1")
        .withEnv("CARPENTER_SFTP_PASSWORD", "changeit")
        .withExposedPorts(22)
        .waitingFor(Wait.forHealthcheck());
sftp.start();
var host = sftp.getHost();
var port = sftp.getMappedPort(22);
```

Every new container has new host keys, so let the client of a test accept any
key, or mount `/etc/ssh/keys`.

## Compose

`deploy/` holds a Compose file that keeps the data in volumes and takes every
capability from the container that the server does not need. Run these from the
repository root:

```bash
cp deploy/.env.example deploy/.env    # then set a password in deploy/.env
docker compose -f deploy/compose.yml up -d
```

The settings are in `deploy/.env`: the variables from above, and these two.

| Variable                  | Default  | Description                                 |
| ------------------------- | -------- | ------------------------------------------- |
| `CARPENTER_SFTP_TIMEZONE` | `UTC`    | Container timezone, in place of `TZ`        |
| `VERSION`                 | `latest` | Image tag to run, see [Versions](#versions) |

Put the password in single quotes. Otherwise Compose treats `$` as the start of
a variable and cuts the password short.

Run `docker compose -f deploy/compose.yml up -d` again to apply changes.

### Connecting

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

## Versions

Images are published for amd64 and arm64 as
`ghcr.io/carpenter-softworks/sftpserver`, and the changes are listed in the
[changelog](CHANGELOG.md).

| Tag      | Moves to                             |
| -------- | ------------------------------------ |
| `1.0.0`  | nothing, it always stays the same    |
| `1.0`    | the newest fix of 1.0                |
| `1`      | the newest version without a break   |
| `latest` | the newest version, breaks included  |

Versions follow [semantic versioning](https://semver.org). These are the
interface, and only a new major version changes them in a way that breaks their
use:

- the environment variables and their defaults
- port 22 in the container
- the volume paths `/home/<user>/data` and `/etc/ssh/keys`
- what the image tags mean

Everything else can change in any version, such as the versions of Alpine and
OpenSSH, the algorithms they offer, and the text of the log.

## Limits

- A read-only root filesystem (`docker run --read-only`) is not supported: the
  user is created at startup, which writes to `/etc`.
- There is one user, with a password. Public keys are not supported.
- The health check only confirms that sshd listens, not that a login works.

## Troubleshooting

Check the container's health and logs:

```bash
docker compose -f deploy/compose.yml ps
docker compose -f deploy/compose.yml logs sftpserver
```

## Development

`make build` builds the image as `ghcr.io/carpenter-softworks/sftpserver:dev`,
and `make test` tests it. To run it with Compose, set `VERSION=dev` in
`deploy/.env`. [`AGENTS.md`](AGENTS.md) describes the layout and the gates.
