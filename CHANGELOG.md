# Changelog

All notable changes for users of the image are documented here. Versions follow
[semantic versioning](https://semver.org).

## [2.0.0]

### Added

- More than one user. `sftp-user`, run through `docker exec`, adds, lists,
  disables, enables and removes users and changes their passwords, without a
  restart.
- Removing or disabling a user ends their open sessions.
- Logins with public keys, which `sftp-user add-key` adds.
- Several users can share a home (`--home`), and a user can be read-only
  (`--read-only`). `sftp-user set` changes both later.
- Production mode, which `CARPENTER_SFTP_MODE=production` turns on. Too many
  failed logins block an address for a while, and the server does not start with
  `CARPENTER_SFTP_PASSWORD` or `CARPENTER_SFTP_USER`, without volumes, or with a
  volume below `data` or a shared folder. Test mode stays the default.
- `deploy/compose.production.yml` runs production mode, with a read-only root
  filesystem and limits on the processes and the log.
- The container runs with a read-only root filesystem, if `/run` is a tmpfs and
  the volumes are mounted.
- `deploy/compose.shared-folder.yml`, an example of one folder in two homes.
- The users are kept in `/etc/sftpserver/users`, with hashed passwords. Mount a
  volume at `/etc/sftpserver` to keep them, or a folder with a file of your own.
- `CARPENTER_SFTP_PASSWORD` can be left unset when there is such a file.
- `deploy/compose.yml` has two new volumes: `sftp-users` for that file and
  `sftp-homes` for the files of added users.

### Changed

- **Breaking:** user names have at most 32 characters and no `$` at the end, and
  `unknown` is reserved.
- **Breaking:** after a change of `CARPENTER_SFTP_USER`, the user with the old
  name can still log in if the users are on a volume, as with the new
  `deploy/compose.yml`. `sftp-user remove` ends that.
- `CARPENTER_SFTP_GID` applies to every user, and `CARPENTER_SFTP_UID` to every
  user without an ID of their own.
- A password of more than 256 bytes is refused. Before, nobody could log in with
  one.
- **Breaking:** the start gives files of `root` to the user also next to `data`,
  so that they can use a new volume at a path such as `/home/<user>/shared`.
  Files of other owners stay as they are, and with `:ro` those of `root` do too.
- **Breaking:** the group ID of the image's new group `sftpreadonly` is refused
  as `CARPENTER_SFTP_GID`. With it, every user could only read.
- `deploy/compose.yml` gives the container `DAC_OVERRIDE` in place of
  `DAC_READ_SEARCH`, which can lead out of a container. Change that in a copy of
  your own too. The old one keeps working.
- sshd accepts public keys. In production mode, a client whose SSH agent holds
  many of them can fail with "Too many authentication failures" before it asks
  for the password. Turn them off in the client with
  `-o PubkeyAuthentication=no`.
- In test mode, a connection ends after 100 wrong passwords instead of 6.
- Files that cannot be given to their user at the start are reported in the log.
  They no longer keep the server from starting.
- `/etc/passwd`, `/etc/shadow` and `/etc/group` are symlinks to generated files.

## [1.0.0]

The first published version. Changes are relative to the image that had to be
built locally.

### Added

- The image is published for amd64 and arm64 as
  `ghcr.io/carpenter-softworks/sftpserver`, with an SBOM and build provenance.

### Changed

- The image's name is `ghcr.io/carpenter-softworks/sftpserver` in the Compose
  file too.
- `make build` replaces `build.sh` and tags the image `:dev`.
- A container is healthy after about a second instead of five.
- The Compose file drops every capability that the server does not need and sets
  `no-new-privileges`.
- `root`, the image's other users and their user IDs are refused as the SFTP
  user.
- The user has no login shell, and sshd refuses every kind of forwarding.

### Fixed

- Parallel logins are no longer dropped: up to 500 can be in progress at once.
- Files directly in `data` get the configured owner at start. Until now only
  folders did.
- A plain `docker run` needs only the password. The other variables have the
  documented defaults.
- The log no longer holds the sshd configuration, nor a line for every health
  check.

### Security

- The image takes Alpine's current packages when it is built, which fixes
  CVE-2026-124747 in BusyBox.
