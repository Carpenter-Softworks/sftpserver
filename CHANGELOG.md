# Changelog

All notable changes for users of the image are documented here. Versions follow
[semantic versioning](https://semver.org).

## Unreleased

### Added

- More than one user. `sftp-user`, run through `docker exec`, adds, lists,
  disables, enables and removes users and changes their passwords, without a
  restart.
- Removing or disabling a user ends their open sessions.
- The users are kept in `/etc/sftpserver/users`, with hashed passwords. Mount a
  volume at `/etc/sftpserver` to keep them, or a folder with a file of your own,
  and then leave `CARPENTER_SFTP_PASSWORD` unset.
- The Compose file has two new volumes: `sftp-users` for that file and
  `sftp-homes` for the files of added users.

### Changed

- `CARPENTER_SFTP_UID` and `CARPENTER_SFTP_GID` apply to every user without a
  user ID of their own.
- User names have at most 32 characters, and no `$` at the end.
- A password of more than 256 bytes or more than one line is refused.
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
