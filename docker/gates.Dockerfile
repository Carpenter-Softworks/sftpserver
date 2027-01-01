# Nobody builds this. It only pins the tool images that the Makefile and the
# release workflow run, so that Dependabot updates them and `make lint-pins`
# checks them.
FROM koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149
FROM mvdan/shfmt:v3.15.0@sha256:4c931dbe323812524e4ca7bd8d845eca0733067ad89123d518d2a4aa5c886a25
FROM hadolint/hadolint:v2.20.0@sha256:7e7f666cce0dbb21a0e4b0fea3de46ad2bb721202c45ec6653412292fce94d42
FROM rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
FROM ghcr.io/zizmorcore/zizmor:1.34.0@sha256:7f345fd799c6c70a228d2e32e36cd5cf679fd622bc4431bc9cd8a8c02cda27c3
FROM ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36
FROM moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c
FROM tonistiigi/binfmt:qemu-v10.2.3@sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0
FROM docker/buildkit-syft-scanner:1.13.0@sha256:a190379321cf51fba8c284a1834555b55e7bf58d577d574db23370461defc430
