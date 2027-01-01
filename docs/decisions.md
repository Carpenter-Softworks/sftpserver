# Decisions

Each entry records one decision: the context, the decision, the alternatives
rejected and why, and the consequences. `make lint-repo` checks each entry's
`## ADR-N` heading, that it has exactly one `**Status:**` (Accepted or
Proposed), and that a `**Premise:**` has a `**Guard:**` naming how it is
watched; it does not check the section layout.

## ADR-1: Users share data by sharing a home

**Status:** Proposed
**Date:** 2027-01-01

Context: 2.0.0 adds multiple users, and some of them have to work on the same
files. Each login is confined to one directory with `ChrootDirectory`, and sshd
requires that directory to belong to root.

Decision: each login is locked into a home, several logins may use the same
home, and any of them can be read-only. Logins share one UID by default, so that
they can overwrite each other's files, and the logins of one home must share it.
A single folder is shared between two homes by mounting one Docker volume into
both.

Rejected:

- **One tree for everyone, with group permissions per share.** It changes the
  paths of 1.0.0, shows each user the names of the others, and members could not
  overwrite each other's uploads, which arrive with mode `0644`.
- **Different UIDs in one home, with the files given to the first of them.** The
  others could then no longer change the files that they uploaded.
- **Bind mounts made inside the container.** They need the capability
  `SYS_ADMIN`, which is far more than an SFTP server should have.

Consequences: the paths of 1.0.0 stay as they are. Files do not show which login
uploaded them, since the logins of one home share a UID.

## ADR-2: The web GUI is a second image, on Quarkus and Qute

**Status:** Proposed
**Date:** 2027-01-01

Context: 3.0.0 adds an optional web GUI that manages users and nothing else.
Most users run this image in tests and need no GUI, so the plain image must not
grow because of it.

Decision: the GUI is written in Java with Quarkus and its template engine Qute.
It ships as an image of its own from the same Dockerfile, tagged `3.0.0-web`,
with `web` as its moving tag. The plain image contains no Java.

Rejected for the stack:

- **Go.** It is a new language for the maintainers, and devkit has no gates for
  it.
- **Vaadin Flow.** It makes the heaviest image, and its npm and Vite packages
  are a supply chain of their own.

Rejected for the name:

- **`-gui`.** The maintainers prefer `-web`.
- **`-full`.** It does not say what it adds.
- **`-lite` for the plain image.** `latest` would then name the image with the
  GUI, and everyone upgrading from 2.x would get it.

Consequences: each version releases two images, and both are tested and scanned.
Before the GUI is built, 3.0.0 measures the JVM against a native build, and
confirms that a GUI of our own still beats pointing users to an existing server.

## ADR-3: One file holds the users, and the variables own the first one

**Status:** Proposed
**Date:** 2027-01-01

Context: 2.0.0 keeps its users in one file on a volume, which a command changes
at runtime. The variables of 1.0.0 create the first user, and people change that
password by editing `.env` and starting the container again. So the file and the
variables can disagree.

Decision: while `CARPENTER_SFTP_PASSWORD` is set, every start writes it to the
file for `CARPENTER_SFTP_USER`, and the command refuses to change that password
or to remove that user. Without the variable, the file alone counts.
`CARPENTER_SFTP_UID` and `CARPENTER_SFTP_GID` are settings of the whole server
and not part of the file, where a user may have an ID of their own.

The file has one setting per line below each user, and the command keeps the
comments in it. `passwd`, `shadow` and `group` are generated from it as a whole
and switched at once, so no login sees a file that is half written.

Rejected:

- **The variables only create the user.** A password changed in `.env` would not
  apply, and the old one would stay valid. Only the log could say so.
- **The last change wins.** It needs a record of the last applied variable, and
  setting the variable back to an earlier value would do nothing.
- **The user ID of the variable is copied into the file.** Changing the variable
  would then no longer reach the users that exist already.
- **One line per user, like `passwd`.** Several keys of a user do not fit on it.
- **YAML or JSON.** It needs a parser in the image.
- **`adduser` at runtime.** It refuses a user ID that is in use, and it changes
  the account files one after the other.

Consequences: whoever runs the command sees a conflict at once, while a start
overwrites the password silently. A program that manages the users, such as the
GUI of 3.0.0, cannot change the password of the variables' user or remove them
until the password variable is gone.
