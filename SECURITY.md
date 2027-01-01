# Security

## Reporting a vulnerability

**Please do _not_ report security vulnerabilities through public GitHub
issues.**

Instead, [report it
privately](https://github.com/Carpenter-Softworks/sftpserver/security/advisories/new)
through GitHub's private vulnerability reporting on this repository.

In test mode, the default, failed logins are not rate-limited. That is intended
and no vulnerability.

In both modes it is a vulnerability if a user can leave their home, if somebody
can log in as a user who is disabled or removed, or if a read-only user can
change something. In production mode it is also one if somebody gets around the
limit on failed logins from one address. Clients that share an address can lock
each other out, and one user can take all sessions or fill the disk: the README
documents these.

## Supported versions

Only the latest release receives security fixes.
