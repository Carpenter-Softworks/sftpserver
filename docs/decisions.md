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
they can overwrite each other's files. A single folder is shared between two
homes by mounting one Docker volume into both.

Rejected:

- **One tree for everyone, with group permissions per share.** It changes the
  paths of 1.0.0, shows each user the names of the others, and members could not
  overwrite each other's uploads, which arrive with mode `0644`.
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
