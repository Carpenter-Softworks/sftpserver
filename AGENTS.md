# sftpserver

An SFTP server in a container, for integration tests and for production,
published by Carpenter Softworks under the MIT license. It runs OpenSSH on
Alpine Linux. Test mode is the default and has to stay as easy to use as it is.

Read `docs/decisions.md` before proposing a design: it records what is settled
and which alternatives were rejected. Record a new load-bearing decision there,
in the same entry format. `make lint-repo` checks each entry's `## ADR-N`
heading and that it has exactly one `**Status:**`, Accepted or Proposed.

## Layout

- `bash/entrypoint.sh`: applies the variables and the users file at startup, and
  starts sshd. It runs under BusyBox `sh`, so it is POSIX shell, not bash.
- `bash/sftp-user.sh`: the command `sftp-user`, which manages the users. It
  alone reads and writes `/etc/sftpserver/users`, and generates the account
  files and the authorized keys in `/run/sftpserver` from it. POSIX shell too.
- `docker/sshd_config`: the server's configuration. Nothing changes it at
  startup. `docker/sshd_config.production` has what differs in production mode,
  and includes it.
- `docker/Dockerfile`: the image. The build context is the repository root, and
  `.dockerignore` excludes every file it does not name.
- `deploy/`: the Compose files for users. `compose.yml` with its example
  settings is for tests, `compose.production.yml` for production, and
  `compose.shared-folder.yml` is an example to use on top of one of them.
- `tests/run.sh`: the integration tests. They start throwaway containers of
  the image on random loopback ports and remove them afterwards.

## Gates

- `make lint-repo`: the repository gates (`devkitw`, pins, decisions log,
  secrets, Markdown) and the three linters below. Run it before every commit.
  It needs Node, npm and Docker.
- `make lint-shell` (shellcheck, shfmt), `make lint-docker` (hadolint) and
  `make lint-workflows` (actionlint, zizmor) run in containers, with versions
  pinned in `docker/gates.Dockerfile`.
- `make scan`: trivy fails on fixable HIGH and CRITICAL vulnerabilities in
  `$(IMAGE)`, which must exist locally (`make build scan`). It needs Docker.
- `make test`: builds the image and runs the integration tests. It needs
  Docker with Compose and an OpenSSH client, 8.4 or later. To run single cases,
  name them after `make build`: `tests/run.sh login_ok restart`. `IMAGE`
  selects another image.
- `make gate`: `make lint-repo` and `make test`. Run it before a push.
  `make hooks` installs it as a push hook, once per clone and after each devkit
  bump.

## Releasing

A pushed tag `X.Y.Z` or `X.Y.Z-rcN` starts
`.github/workflows/release.yml`. Only the maintainer tags: an agent never runs
`make tag`.

1. Give the version a section in `CHANGELOG.md`, headed `## [X.Y.Z]`, through a
   pull request. A release candidate uses the section of its final version.
2. Run `make tag` on an up-to-date `main`. It also accepts other spellings, such
   as `1.0.0rc1`, which start no release.

After a change to the release workflow or to a Dockerfile, release an `-rcN`
first: it moves no other tag. After the very first push, somebody with admin
rights checks that the package is public and linked to the repository.

`.github/workflows/scan.yml` scans the released image every day. It opens an
issue when a new release is due, and another one when `main` has had no commit
for 45 days, because GitHub stops scheduled workflows after 60 days without
activity. A red run means that the scan or its report failed.

## Rules

- devkit is pinned in `devkit.toml`. Never edit `devkitw`: a bump copies the new
  one in, and `make lint-repo` verifies it.
- The version of a release is its git tag, such as `1.0.0`, without a `v`. No
  file repeats it.
- `README.md` lists under "Versions" the interface that semantic versioning
  covers. Changing it in a way that breaks users needs a new major version.
- Describe what changes for users under "Unreleased" in `CHANGELOG.md`.
- Work lands on `main` only through a branch and a pull request.
- A fix for a failing gate fixes the cause. Do not suppress a finding without a
  recorded reason next to the suppression.
- Never commit secrets, and never log passwords.
