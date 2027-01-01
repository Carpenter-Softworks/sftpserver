# Carpenter SFTP Server

A small SFTP server in a container, for integration tests. It runs OpenSSH on
Alpine Linux. Every user logs in with a password or a public key, is confined to
one directory and has no shell access.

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

Without volumes, files, added users and host keys are lost when the container is
removed. To keep them, use [Compose](#compose) or mount the paths under [Stored
data](#stored-data).

## Configuration

| Variable                  | Default        | Description                       |
| ------------------------- | -------------- | --------------------------------- |
| `CARPENTER_SFTP_PASSWORD` | none           | Password of the first user        |
| `CARPENTER_SFTP_USER`     | `carpenter`    | Name of the first user            |
| `CARPENTER_SFTP_UID`      | `1000`         | User ID that owns uploaded files  |
| `CARPENTER_SFTP_GID`      | `1000`         | Group ID that owns uploaded files |
| `TZ`                      | `UTC`          | Timezone, such as `Europe/Berlin` |

The password is required unless there is a [users file](#the-users-file). The
image's own users, such as `root`, and their user IDs are refused, and so is the
group ID of the image's group `sftpreadonly`.

## Users

The variables create the first user. Since 2.0.0, `sftp-user` manages more of
them while the server runs, and needs no restart:

```bash
docker exec -it sftpserver sftp-user add alice    # asks for the password
docker exec sftpserver sftp-user list
```

| Command                                 | Effect                                                        |
| --------------------------------------- | ------------------------------------------------------------- |
| `sftp-user list`                        | Lists the users                                               |
| `sftp-user add NAME [OPTION...]`        | Adds a user                                                   |
| `sftp-user set NAME OPTION...`          | Changes the options of a user                                 |
| `sftp-user password NAME`               | Changes the password                                          |
| `sftp-user add-key NAME`                | Adds [public keys](#public-keys)                              |
| `sftp-user list-keys NAME`              | Lists the keys of a user                                      |
| `sftp-user remove-key NAME FINGERPRINT` | Removes a key                                                 |
| `sftp-user disable NAME`                | Refuses logins and ends open sessions, but keeps the user     |
| `sftp-user enable NAME`                 | Allows logins again                                           |
| `sftp-user remove NAME`                 | Removes the user and ends open sessions, but keeps the files  |
| `sftp-user apply`                       | Applies your own changes to the [users file](#the-users-file) |

| Option          | For          | Effect                                                     |
| --------------- | ------------ | ---------------------------------------------------------- |
| `--uid N`       | `add`        | The user ID that owns the uploads, in place of the default |
| `--home HOME`   | `add`, `set` | Uses the home `/home/HOME`, which several users can share  |
| `--read-only`   | `add`, `set` | Allows downloads only                                      |
| `--read-write`  | `set`        | Allows uploads again                                       |
| `--no-password` | `add`, `set` | No password. `sftp-user password` sets one later           |

Only `disable` and `remove` end open sessions. Every other change applies from
the next login on. To apply one at once, disable the user and enable them again.

In a script, `add` and `password` read the password from standard input:

```bash
echo 'changeit' | docker exec -i sftpserver sftp-user add bob
```

A name, of a user or of a home, has at most 32 characters: letters, digits, `_`,
`.` and `-`, the last two not in front. No user can be called `unknown`. A
password has at most 256 bytes. `list` prints the columns `NAME`, `UID`, `HOME`,
`ACCESS` (`read-write` or `read-only`), `PASSWORD` (`yes` or `no`), `KEYS` (how
many) and `STATUS` (`enabled` or `disabled`).

The exit status is `0` when the change is done, `1` when it was refused or
failed, `2` for a wrong call, and `3` when the user is disabled but a session
did not end. Repeat a `disable` or `remove` that did not exit with `0`. If it
exits with `3` again, restart the container first.

While `CARPENTER_SFTP_PASSWORD` is set, every start gives that password to
`CARPENTER_SFTP_USER`. So `sftp-user` refuses to change it or to remove that
user, but can disable them. Change the variable instead, or unset it once the
[users file](#the-users-file) is on a volume.

If you change `CARPENTER_SFTP_USER`, the next start adds the new user. With the
users file on a volume the old one stays, and can log in until you disable or
remove them.

### Public keys

`add-key` reads public keys from standard input, one per line:

```bash
docker exec sftpserver sftp-user add backup --no-password
docker exec -i sftpserver sftp-user add-key backup < ~/.ssh/id_ed25519.pub
```

Ed25519, RSA, ECDSA and security keys work. A line starts with the type of the
key, such as `ssh-ed25519`. Options in front of it, such as `command=`, are
refused. `add-key` and `list-keys` print the fingerprint, type and comment of
each key, and `remove-key` takes the fingerprint.

### Homes and shared files

A user has a home of their own, `/home/<user>`, unless you give them another
with `--home`. Users with the same home see and change the same files:

```bash
docker exec sftpserver sftp-user set alice --home team
docker exec sftpserver sftp-user set bob --home team --read-only
```

They must have the same user ID. `set --home` moves no files: the user sees what
is in the new home, and the old files stay where they are. A new user gets what
is already in their home: the files of a removed user with that name, or here,
with the name `team`, those of alice and bob. If such files belong to another
user ID, restart the container. Only a start gives such files to the user.

To share a single folder instead, mount one volume into several homes, next to
`data`. In a home where it has `:ro`, nobody can change it. Volumes can only be
added to a new container, so keep the users and the homes in volumes too:

```bash
docker run -d --name sftpserver \
  -p 127.0.0.1:2222:22 \
  -v sftp-users:/etc/sftpserver -v sftp-homes:/home \
  -v sftp-shared:/home/team/shared \
  -v sftp-shared:/home/backup/shared:ro \
  -e CARPENTER_SFTP_PASSWORD='changeit' \
  ghcr.io/carpenter-softworks/sftpserver:1
```

All users in whose home it has no `:ro` need the same user ID, read-only ones
too, because every start gives it to them. If it holds files already, restart
the container after you have added its users. A home itself and its `data`
cannot have `:ro`. Use `--read-only` for that.

**Never mount anything below `data` or below a shared folder, and never mount a
folder that users could write to as a home.** The names in it can be a trap.
With a link, a user sends the next volume to another place, such as over the
users file. In a home, they can make sshd run a program of theirs.

### The users file

`sftp-user` keeps the users in `/etc/sftpserver/users`. To keep them when the
container is replaced, mount a volume at `/etc/sftpserver`, and one at `/home`
for their files. The [Compose](#compose) file does both.

You can also write the file yourself. Leave `CARPENTER_SFTP_PASSWORD` unset
then, or every start adds its user to your file:

```text
# Comments need lines of their own. Those above a user are removed with it.
user alice
  password $6$...

user backup
  uid 2000
  key ssh-ed25519 AAAAC3... backup server
  key ssh-ed25519 AAAAC3... new backup server

user guest1
  password $6$...
  home alice
  readonly
  disabled
```

`uid`, `password`, `home`, `readonly` and `disabled` can each stand once below a
user, and `key` more than once. A user without `password` and `key` cannot log
in.

- **The password is a hash:** sha512 (`$6$`), sha256 (`$5$`) or bcrypt
  (`$2b$`). `openssl passwd -6` asks for a password and prints one. yescrypt
  (`$y$`), the default of Debian and others, does not work on Alpine.
- **After a change of your own,** run `sftp-user apply` or restart the
  container. Both name the lines with mistakes: `apply` then changes nothing,
  and the server does not start. They can miss a key that is cut off, which
  `sftp-user list-keys NAME` finds.
- **Before you change a `uid` or delete a user by hand,** disable the user with
  `sftp-user disable NAME`. Otherwise their open sessions go on until the
  container restarts. The next start gives existing files to a new `uid`.
- **Add keys that others sent you with `sftp-user add-key`.** It refuses lines
  that are not keys. In this file they could add a user.
- **Mount the folder, not the file.** A folder of the host must belong to
  `root`. Run `chmod 600` on the file, because it holds password hashes.
- **Mounted read-only, or as a single file,** it works too, but `sftp-user`
  cannot change it, and the server does not start with
  `CARPENTER_SFTP_PASSWORD` set. To end the sessions of a user whom you disabled
  in the file, run `sftp-user disable NAME`.
- **Do not let two containers change the same file.** They do not wait for each
  other.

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

To manage the [users](#users), call `sftp-user` through Compose. Input from a
file or a pipe needs `-T`:

```bash
docker compose -f deploy/compose.yml exec sftpserver sftp-user add alice
echo 'changeit' |
  docker compose -f deploy/compose.yml exec -T sftpserver sftp-user add bob
```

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
| `sftp-data`      | `/home/<user>/data`   | Files in the home of that name          |
| `sftp-homes`     | `/home`               | Files in all other homes                |
| `sftp-users`     | `/etc/sftpserver`     | The [users file](#the-users-file)       |
| `sftp-host-keys` | `/etc/ssh/keys`       | SSH host keys, generated on first start |

At every start, everything in a home is given to the ID of its users and the
configured group ID. Only `/home` and the home itself belong to `root`. Keep
that in mind when you mount a folder of the host there. A folder next to `data`
stays as it is if you mount it with `:ro`. The log then says that some files
could not be changed, which does not matter as long as the user can read them.
Stop a container before you start another one with the same volumes.

`<user>` is the value of `CARPENTER_SFTP_USER`, and `sftp-data` follows it, also
when the password is unset. If you change that name, the files in it move to the
new name, and the old user finds an empty folder.

The volumes survive restarts and upgrades. To start over with no files, no added
users and new host keys:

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
- the volume paths `/home`, `data` and other folders in a home,
  `/etc/sftpserver` and `/etc/ssh/keys`
- the format of the users file
- the calls of `sftp-user`, their exit status, and the output of `list`,
  `list-keys` and `add-key`
- what the image tags mean

Everything else can change in any version, such as the versions of Alpine and
OpenSSH, the algorithms they offer, and the text of the log.

## Limits

- A read-only root filesystem (`docker run --read-only`) is not supported.
- Nothing limits how much a user can upload. On a full disk `sftp-user` changes
  nothing, and the server may not start until you free some space.
- The health check only confirms that sshd listens, not that a login works.

## Troubleshooting

Check the container's health and logs:

```bash
docker compose -f deploy/compose.yml ps
docker compose -f deploy/compose.yml logs sftpserver
```

If a client fails with "Too many authentication failures" before it asks for the
password, its SSH agent holds many keys, and each one counts as an attempt. Turn
them off with `sftp -o PubkeyAuthentication=no`, or name the right one with
`sftp -i KEY -o IdentitiesOnly=yes`.

## Development

`make build` builds the image as `ghcr.io/carpenter-softworks/sftpserver:dev`,
and `make test` tests it. To run it with Compose, set `VERSION=dev` in
`deploy/.env`. [`AGENTS.md`](AGENTS.md) describes the layout and the gates.
