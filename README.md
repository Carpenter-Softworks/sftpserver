# Carpenter SFTP Server

An SFTP server in a container, to exchange files with people and programs. It
runs OpenSSH on Alpine Linux, in production or in integration tests.

- **Every user is confined** to one directory, has no shell access, and logs in
  with a password or a public key.
- **Users are managed while the server runs.** [`sftp-user`](#users) adds,
  changes, disables and removes them without a restart.
- **Users can share files,** and each of them can be limited to downloads.
- **[Production mode](#in-production)** slows down password guessing, and does
  not start if files, users or host keys would be lost with the container.
- **[Test mode](#in-tests)** needs only a password, is ready after about a
  second and does not lock out tests that use wrong passwords.
- **Images for amd64 and arm64** follow [semantic versioning](#versions), and
  come with an SBOM and build provenance.

## Modes

> **Test mode is the default.** It does not limit failed logins, so that tests
> with wrong passwords don't lock out other clients. For a server that stays up
> and that others can reach, turn on [production mode](#in-production).

|                        | Test mode                      | Production mode                  |
| ---------------------- | ------------------------------ | -------------------------------- |
| Turned on by           | default                        | `CARPENTER_SFTP_MODE=production` |
| Repeated failed logins | not limited                    | block the address for a while    |
| Logins in progress     | 500                            | 100, and 20 from one address     |
| Time to log in         | 120 s                          | 30 s                             |
| Clients that vanished  | can stay connected for hours   | are gone after 4 minutes         |
| First user             | from variables or a users file | with `sftp-user` or a users file |
| Volumes                | optional                       | required                         |
| Compose file           | `deploy/compose.yml`           | `deploy/compose.production.yml`  |

## In production

`deploy/compose.production.yml` starts the server in production mode, on port
2222 of all IPv4 addresses. It needs no settings. Clone the repository, start
the server and add a user with a public key:

```bash
git clone https://github.com/Carpenter-Softworks/sftpserver.git
cd sftpserver
docker compose -f deploy/compose.production.yml up -d --wait
docker compose -f deploy/compose.production.yml exec sftpserver \
  sftp-user add alice --no-password
docker compose -f deploy/compose.production.yml exec -T sftpserver \
  sftp-user add-key alice < alice.pub
```

[Users](#users) has the other commands. Users land in `/`, which is read-only,
and upload into `data/`. Give them the fingerprint of the host key, so that they
can compare it when they connect for the first time:

```bash
docker compose -f deploy/compose.production.yml exec sftpserver \
  ssh-keygen -lf /etc/ssh/keys/ssh_host_ed25519_key.pub
```

The file also makes the root filesystem read-only, takes every capability from
the container that the server does not need, and limits the processes and the
log. Without Compose, take over all of its options, and check that the log says
`Production mode:`.

In production mode the server does not start:

- **with `CARPENTER_SFTP_PASSWORD` or `CARPENTER_SFTP_USER`.** They create a
  user for tests, whose password everyone who can inspect the container can
  read.
- **without volumes** at `/home`, `/etc/sftpserver` and `/etc/ssh/keys`. The
  files, the users and the host keys would be lost with the container. Use named
  volumes or folders of the host.
- **with a volume below `data` or below a shared folder,** such as at
  `/home/alice/data/archive`. Mount it next to `data`: see [Homes and shared
  files](#homes-and-shared-files). A folder of the host counts too if another
  file system is mounted that deep in it.

### Failed logins

After four failed connections in a row, sshd refuses the address for about 20
seconds, and after many at once for a few minutes. Connections on which nobody
logs in within 30 seconds count too.

- **Use keys, or long random passwords.** The limit slows down guessing, but
  still leaves about one guess a second to each address.
- **Check that the server sees the addresses of your clients.** Log in from two
  machines and look for `Accepted` in the log. If both have the same address,
  something in between replaces it, such as Docker Desktop or a proxy. The
  failed logins of one client then lock out all of them.
- **Publish the port on an IPv4 address,** as the Compose file does. Clients
  that come over IPv6 would all have the address of Docker's own proxy.
- **Limit who can reach the port,** if you know where your clients are. Many
  addresses together can still take all logins in progress. A firewall such as
  ufw does not protect a port that Docker publishes: see [Docker's
  documentation](https://docs.docker.com/engine/network/packet-filtering-firewalls/).

### What it does not do

- **Log file transfers.** The log has the logins, and the fingerprint of the key
  that was used. The Compose file keeps the last 50 MB, and an update starts a
  new log. Let Docker send it elsewhere if you need it for longer.
- **Limit what one user takes:** see [Limits](#limits).
- **Give each user a user ID of their own.** They share one by default, so only
  their homes separate them, and files do not show who uploaded them. Add a user
  with `--uid N` for an ID of their own. Users who share a home, or a folder
  that both can write to, need the same one.
- **Check what users upload.** Programs that read the files should mount the
  volume with `:ro` and not follow links in it. A user can make links to any
  path.
- **Update itself.** Only the latest version gets fixes, also those of OpenSSH
  and Alpine. Pull it and start the container again, with every `-f` file that
  you use:

```bash
docker compose -f deploy/compose.production.yml pull
docker compose -f deploy/compose.production.yml up -d
```

After a new major version, change the image tag in the file too. The
[changelog](CHANGELOG.md) says what breaks.

## In tests

### Quick start

```bash
docker run -d --name sftpserver \
  -p 127.0.0.1:2222:22 \
  -e CARPENTER_SFTP_PASSWORD='changeit' \
  ghcr.io/carpenter-softworks/sftpserver:2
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

### Waiting for the server

The container is healthy about a second after its start, as soon as sshd
listens. Wait for that instead of sleeping.

### Several users and keys

Write the users into a file, such as `test-users`. This one works as it is. Bob
sees the files of alice, but can only download them:

```text
# Password: alice-secret
user alice
  password $6$5Sx/tgrq7LFuJuRP$27MTTym4aiRDxxaeoWxdT9KSg0XeWXTCLm87P4ULZBmvlVfqRdMor2eHiWtIcfQzHHgkoeRXZeU8lT3Jt5xDL.

# Password: bob-secret
user bob
  password $6$TCBPR25zIPfEm61K$SszpgpQd4.3TfKAAGWSGrEvvluufPumz4C4DCPpApBElfWihgV7izZ.gzxmlpbLRo90s.iQpzN5MUbbH5bXt..
  home alice
  readonly
```

For a login with a key, create one for the tests and add a user with its public
half. Run this only once, because a second carol keeps the server from starting:

```bash
ssh-keygen -q -t ed25519 -N '' -f test-key
printf '\nuser carol\n  key %s\n' "$(cat test-key.pub)" >> test-users
```

If the server of the [quick start](#quick-start) still runs, remove it, and
forget its host key:

```bash
docker rm -f sftpserver
ssh-keygen -R '[localhost]:2222'
```

Then mount the file, in place of the password variable:

```bash
docker run -d --name sftpserver \
  -p 127.0.0.1:2222:22 \
  --mount type=bind,src="$PWD/test-users",dst=/etc/sftpserver/users,readonly \
  ghcr.io/carpenter-softworks/sftpserver:2
```

Alice and bob log in with their passwords, and carol with the key:

```bash
sftp -i test-key -o IdentitiesOnly=yes -P 2222 carol@localhost
```

Restart the container after a change to the file. [The users
file](#the-users-file) explains all settings, and how to hash other passwords.

Without a file, [`sftp-user`](#users) can add users and keys to the server of
the quick start while it runs.

### GitHub Actions

A service container is healthy before the first step runs:

```yaml
jobs:
  test:
    runs-on: ubuntu-latest
    services:
      sftp:
        image: ghcr.io/carpenter-softworks/sftpserver:2
        env:
          CARPENTER_SFTP_PASSWORD: changeit
        ports:
          - 2222:22
    steps:
      - run: ./run-tests.sh # reaches the server on localhost:2222
```

It starts before the checkout, so it cannot mount a [users
file](#several-users-and-keys) from your repository. Load the file in a step
after the checkout. Commit it without carol and her key, which the step creates:

```yaml
    steps:
      - uses: actions/checkout@v7
      - name: Set up the SFTP users
        env:
          SFTP: ${{ job.services.sftp.id }}
        run: |
          docker exec -i "$SFTP" sh -c 'cat > /etc/sftpserver/users' < test-users
          docker exec "$SFTP" sftp-user apply
          ssh-keygen -q -t ed25519 -N '' -f test-key
          docker exec "$SFTP" sftp-user add carol --no-password
          docker exec -i "$SFTP" sftp-user add-key carol < test-key.pub
      - run: ./run-tests.sh
```

Keep the password variable: the service needs it to start, because the file is
not there yet. The file then replaces the user of the variable.

### Testcontainers

In Java:

```java
var sftp = new GenericContainer<>("ghcr.io/carpenter-softworks/sftpserver:2")
        .withEnv("CARPENTER_SFTP_PASSWORD", "changeit")
        .withExposedPorts(22)
        .waitingFor(Wait.forHealthcheck());
sftp.start();
var host = sftp.getHost();
var port = sftp.getMappedPort(22);
```

For [several users and keys](#several-users-and-keys), put the users file
without carol into the test resources, and copy it in place of setting the
password:

```java
var sftp = new GenericContainer<>("ghcr.io/carpenter-softworks/sftpserver:2")
        .withCopyFileToContainer(
                MountableFile.forClasspathResource("test-users"), "/etc/sftpserver/users")
        .withExposedPorts(22)
        .waitingFor(Wait.forHealthcheck());
```

If the test creates the key itself, build the text of the file there, and pass
it with `withCopyToContainer(Transferable.of(text), "/etc/sftpserver/users")`.

Every new container has new host keys, so let the client of a test accept any
key, or mount `/etc/ssh/keys`.

### Compose

`deploy/compose.yml` keeps the data in volumes and takes every capability from
the container that the server does not need. Run these from the repository root:

```bash
cp deploy/.env.example deploy/.env    # then set a password in deploy/.env
docker compose -f deploy/compose.yml up -d
```

The settings are in `deploy/.env`: these two, and the variables under
[Configuration](#configuration) without the mode. Production mode has a Compose
file of its own.

| Variable                  | Default  | Description                                 |
| ------------------------- | -------- | ------------------------------------------- |
| `CARPENTER_SFTP_TIMEZONE` | `UTC`    | Container timezone, in place of `TZ`        |
| `VERSION`                 | `latest` | Image tag to run, see [Versions](#versions) |

Put the password in single quotes. Otherwise Compose treats `$` as the start of
a variable and cuts the password short.

Run `docker compose -f deploy/compose.yml up -d` again to apply changes.

#### Connecting

| From                                        | Address          |
| ------------------------------------------- | ---------------- |
| The host                                    | `localhost:2222` |
| Another service in the same Compose network | `sftpserver:22`  |

Port 2222 is published on `127.0.0.1` only. For tests from other machines in a
network that you trust, change the port mapping in `deploy/compose.yml` to
`2222:22`. For anything else, use [production mode](#in-production).

## Users

In test mode, variables can create the first user. Since 2.0.0, `sftp-user`
manages more of them while the server runs, and needs no restart:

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

Through Compose, input from a file or a pipe needs `-T`. In production, use
`deploy/compose.production.yml`:

```bash
docker compose -f deploy/compose.yml exec sftpserver sftp-user add alice
echo 'changeit' |
  docker compose -f deploy/compose.yml exec -T sftpserver sftp-user add bob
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
docker exec -it sftpserver sftp-user add carol --home team
docker exec -it sftpserver sftp-user add dave --home team --read-only
```

They must have the same user ID. `set --home` moves no files: the user sees what
is in the new home, and the old files stay where they are. A new user gets what
is already in their home: the files of a removed user with that name, or here,
with the name `team`, those of carol and dave. If such files in `data` belong to
another user ID, restart the container. Only a start gives them to the user.

To share a single folder instead, mount one volume into several homes, next to
`data`. In a home where it has `:ro`, nobody can change it.
`deploy/compose.shared-folder.yml` is an example, in which alice can write and
bob can only read:

```yaml
volumes:
  - sftp-shared:/home/alice/shared
  - sftp-shared:/home/bob/shared:ro
```

Put your own names there, and start the server with both files:

```bash
docker compose -f deploy/compose.production.yml \
  -f deploy/compose.shared-folder.yml up -d
```

Name both files in every later command too, or copy the lines into the first
file. Without them, each of the two gets a folder of their own in its place.

All users in whose home it has no `:ro` need the same user ID, read-only ones
too, because a new volume is given to the first of them. If it holds files of
`root` already, restart the container after you have added its users. Files of
other owners keep them: see [Stored data](#stored-data). A home itself and its
`data` cannot have `:ro`. Use `--read-only` for that.

**Never mount anything below `data` or below a shared folder, and never mount a
folder that users could write to as a home.** The names in it can be a trap.
With a link, a user sends the next volume to another place, such as over the
users file. In a home, they can make sshd run a program of theirs. Production
mode refuses a volume that is mounted too deep, but it cannot tell when a link
has already sent one elsewhere.

### The users file

`sftp-user` keeps the users in `/etc/sftpserver/users`. To keep them when the
container is replaced, mount a volume at `/etc/sftpserver`, and one at `/home`
for their files. Both Compose files do that.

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
  (`$2b$`). `openssl passwd -6` asks for a password and prints one. The LibreSSL
  of macOS cannot do that, but the image can:

  ```bash
  docker run --rm -it --entrypoint mkpasswd \
    ghcr.io/carpenter-softworks/sftpserver:2 -m sha512
  ```

  yescrypt (`$y$`), the default of Debian and others, does not work on Alpine.
- **After a change of your own,** run `sftp-user apply` or restart the
  container. Both name the lines with mistakes: `apply` then changes nothing,
  and the server does not start. They can miss a key that is cut off, which
  `sftp-user list-keys NAME` finds. If the file is missing, `apply` says so, and
  nobody can log in.
- **Before you change a `uid` or delete a user by hand,** disable the user with
  `sftp-user disable NAME`. Otherwise their open sessions go on until the
  container restarts. The next start gives the files in `data` to a new `uid`.
- **Add keys that others sent you with `sftp-user add-key`.** It refuses lines
  that are not keys. In this file they could add a user.
- **Mount the folder, not the file,** so that `sftp-user` can change it. A
  folder of the host must belong to `root`. Run `chmod 600` on the file, because
  it holds password hashes.
- **Mounted read-only, or as a single file,** it works too, but `sftp-user`
  cannot change it, and the server does not start with
  `CARPENTER_SFTP_PASSWORD` set. To end the sessions of a user whom you disabled
  in the file, run `sftp-user disable NAME`. After a change to a single file,
  restart the container: many editors replace the file, and `sftp-user apply`
  then still reads the old one.
- **Do not let two containers change the same file.** They do not wait for each
  other.

## Configuration

| Variable                  | Default     | Description                       |
| ------------------------- | ----------- | --------------------------------- |
| `CARPENTER_SFTP_MODE`     | `test`      | `test` or `production`            |
| `CARPENTER_SFTP_PASSWORD` | none        | Password of the first user        |
| `CARPENTER_SFTP_USER`     | `carpenter` | Name of the first user            |
| `CARPENTER_SFTP_UID`      | `1000`      | User ID that owns uploaded files  |
| `CARPENTER_SFTP_GID`      | `1000`      | Group ID that owns uploaded files |
| `TZ`                      | `UTC`       | Timezone, such as `Europe/Berlin` |

In test mode the password is required unless there is a [users
file](#the-users-file). Production mode refuses it and `CARPENTER_SFTP_USER`.
The image's own users, such as `root`, and their user IDs are refused, and so is
the group ID of the image's group `sftpreadonly`.

## Stored data

| Volume           | Path in the container | Contents                                |
| ---------------- | --------------------- | --------------------------------------- |
| `sftp-data`      | `/home/<user>/data`   | Files in the home of that name          |
| `sftp-homes`     | `/home`               | Files in all other homes                |
| `sftp-users`     | `/etc/sftpserver`     | The [users file](#the-users-file)       |
| `sftp-host-keys` | `/etc/ssh/keys`       | SSH host keys, generated on first start |

At every start, everything in `data` is given to the ID of its users and the
configured group ID. That also changes the files of a folder of the host that
you mount there. Next to `data`, a start only gives away what belongs to `root`,
such as a new volume. Files of other owners stay as they are, so you can mount
sample files there. If users cannot change them but should, give them the right
owner yourself while the container is stopped.

With `:ro`, not even files of `root` change. The log then says that some files
could not be given away, which does not matter as long as the users can read
them. `/home` and the home itself always belong to `root`. Stop a container
before you start another one with the same volumes.

`<user>` is the value of `CARPENTER_SFTP_USER`, and `sftp-data` follows it, also
when the password is unset. If you change that name, the files in it move to the
new name, and the old user finds an empty folder.
`deploy/compose.production.yml` has no such volume: all files are in
`sftp-homes`.

The volumes survive restarts and upgrades. This deletes them, to start over with
no files, no users and new host keys. In production, it takes
`deploy/compose.production.yml`, and volumes that you took over from 1.x need
`docker volume rm`:

```bash
docker compose -f deploy/compose.yml down -v
```

SSH clients will then warn that the host key has changed. Remove the old entry
with:

```bash
ssh-keygen -R '[localhost]:2222'
```

## Upgrading from 1.x

### For tests

Change the image tag to `2`. With Compose, take the new `deploy/compose.yml`,
repeat your own changes in it, and set `VERSION=2` in `deploy/.env`. The
variables, the paths and the port are the same. The [changelog](CHANGELOG.md)
lists the breaks. Two of them matter if you mount volumes or folders:

- The start also gives files of `root` next to `data` to the user. If you mount
  a folder with such files there, `:ro` keeps them as they are.
- If you change `CARPENTER_SFTP_USER`, the user with the old name stays in the
  users file and can still log in. Remove them with `sftp-user remove NAME`.

### From tests to production

The two Compose files are separate projects with volumes of their own, so no
user and no password of your tests gets into production. To take over the
uploads and the host keys of 1.x, do this before the first start:

1. Stop the old server, without `-v`:

   ```bash
   docker compose -f deploy/compose.yml down
   ```

2. Change `deploy/compose.production.yml`: add `sftp-data` in both places, and
   replace the empty `sftp-host-keys:` at the end.

   ```yaml
   services:
     sftpserver:
       volumes:
         - sftp-data:/home/carpenter/data
   volumes:
     sftp-data:
       name: deploy_sftp-data
       external: true
     sftp-host-keys:
       name: deploy_sftp-host-keys
       external: true
   ```

   `carpenter` is the name of your user. `deploy` is the folder of the old
   Compose file: `docker volume ls` shows the full names.

3. If `deploy/.env` sets a time zone, or a user or group ID other than `1000`,
   set `TZ`, `CARPENTER_SFTP_UID` and `CARPENTER_SFTP_GID` under `environment`
   in the same file. Then delete `deploy/.env`, which holds the old password.
4. Start the server and add the user with `sftp-user add carpenter`.

From then on, do not use `deploy/compose.yml` on this host. Its `down -v` can
delete the two volumes that production now uses.

Users whom you added in test mode do not come along. Their files are in the
volume `deploy_sftp-homes`.

## Coming from atmoz/sftp

Clients connect as before, and every user is confined to `/home/<user>` here
too. What changes is how you set up the server:

| atmoz/sftp                                    | Here                                                            |
| --------------------------------------------- | --------------------------------------------------------------- |
| `foo:pass`, as an argument or in `SFTP_USERS` | `CARPENTER_SFTP_USER=foo` and `CARPENTER_SFTP_PASSWORD=pass`    |
| More than one user                            | [`sftp-user add`](#users), or a [users file](#the-users-file)   |
| `/etc/sftp/users.conf`                        | `/etc/sftpserver/users`, in another format                      |
| A hashed password, `foo:$6$...:e`             | `password $6$...` in the users file                             |
| A user ID, `foo:pass:1001`                    | `CARPENTER_SFTP_UID`, or `--uid` for a single user              |
| A group ID, `foo:pass:1001:100`               | `CARPENTER_SFTP_GID`, the same for all users                    |
| A folder, `foo:pass:::upload`                 | `data`, which every home has                                    |
| Public keys in `/home/foo/.ssh/keys`          | [`sftp-user add-key`](#public-keys), or `key` in the users file |
| Host keys in `/etc/ssh`                       | The same files in `/etc/ssh/keys`                               |
| `/etc/sftp.d` and `/etc/ssh/sshd_config.d`    | Nothing. Build an image of your own from this one               |

Passwords in the users file are always hashed. The two variables in the first
row are for tests: [in production](#in-production), every user comes from
`sftp-user` or the users file.

If your tests upload to another folder than `data`, mount a volume with its name
and leave them as they are:

```bash
docker run -d --name sftpserver \
  -p 127.0.0.1:2222:22 \
  -e CARPENTER_SFTP_USER=foo \
  -e CARPENTER_SFTP_PASSWORD='pass' \
  -v /home/foo/upload \
  ghcr.io/carpenter-softworks/sftpserver:2
```

You can keep a volume that you mounted at `/home`, with the files in it. Give
each user the user ID they had before, or they cannot change their old files.

## Versions

Images are published for amd64 and arm64 as
`ghcr.io/carpenter-softworks/sftpserver`, and the changes are listed in the
[changelog](CHANGELOG.md).

| Tag      | Moves to                             |
| -------- | ------------------------------------ |
| `2.0.0`  | nothing, it always stays the same    |
| `2.0`    | the newest fix of 2.0                |
| `2`      | the newest version without a break   |
| `latest` | the newest version, breaks included  |

Versions follow [semantic versioning](https://semver.org). These are the
interface, and only a new major version changes them in a way that breaks their
use:

- the environment variables and their defaults
- what production mode refuses: a new version refuses more only if that fixes a
  vulnerability
- the capabilities and the writable paths that the container needs, as in the
  Compose files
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

- **Sessions:** the production Compose file allows about 170 at once, and
  nothing limits how many of them one user has. When all are taken, nobody can
  log in, `docker exec` fails and the container becomes unhealthy. `docker top`
  still shows whose sessions they are. This makes room and disables the user:

  ```bash
  C=sftpserver-production-sftpserver-1
  docker update --pids-limit -1 $C &&
    docker exec $C sftp-user disable NAME
  docker update --pids-limit 512 $C
  ```

- **Disk:** nothing limits how much a user can upload. Put the volumes that
  users write to on a file system of their own, or a user can fill the disk of
  the host. On a full disk `sftp-user` changes nothing, not even to disable a
  user, and the server may not start. Stop the container, free some space, start
  it again and disable the user.
- **Start:** the server looks at every file before it listens, so millions of
  files delay it.
- **Health check:** it only confirms that sshd listens, not that a login works.

## Troubleshooting

Check the container's health and logs, in production with
`deploy/compose.production.yml`:

```bash
docker compose -f deploy/compose.yml ps
docker compose -f deploy/compose.yml logs sftpserver
```

If a client fails in production mode with "Too many authentication failures",
its SSH agent usually holds too many keys. Name the right one with
`sftp -i KEY -o IdentitiesOnly=yes`, or turn them off with
`sftp -o PubkeyAuthentication=no` to use a password.

If the server closes connections in production mode before it asks for a
password, the log says why. With `penalty`, there were too many [failed
logins](#failed-logins) from that address: wait a few minutes. With
`MaxStartups`, too many logins were in progress at once, from that address or
from all. `fork: Resource temporarily unavailable`, before or after the
password, means that all sessions are [taken](#limits).

## Development

`make build` builds the image as `ghcr.io/carpenter-softworks/sftpserver:dev`,
and `make test` tests it. To run it with `deploy/compose.yml`, set `VERSION=dev`
in `deploy/.env`. [`AGENTS.md`](AGENTS.md) describes the layout and the gates.
