# Base images are digest-pinned rather than tag-pinned. A floating tag means two
# builds of the same commit are not the same build; the digest makes them
# identical. Dependabot's docker ecosystem watches a pinned digest and opens a PR
# when the tag moves, so the pin does not rot silently. The tag is kept next to
# the digest for readability only — Docker resolves the digest and ignores it.
FROM golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build

# GOTOOLCHAIN=local, not the default `auto`. go.mod requires go 1.26.12, bumped
# for the October 2026 standard-library advisories (GO-2026-6599 through
# GO-2026-6617), as 1.26.5 was for GO-2026-5856. Under `auto`, a base image
# that has drifted below that requirement does not fail the build — Go quietly
# downloads the newer toolchain mid-build, turning a hermetic build into one
# with a network dependency and an unpinned compiler. `local` turns exactly
# that situation into a loud error naming both versions, which is the signal
# we want.
ENV GOTOOLCHAIN=local

WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .

ARG VERSION=dev
ARG COMMIT=none
ARG BUILD_TIME=unknown

# CGO_ENABLED=0 is mandatory, not a preference. modernc.org/sqlite is pure Go,
# so disabling cgo costs nothing and keeps the binary static — which is what lets
# it run on distroless/static. With cgo left on, the binary links against musl
# and distroless reports "no such file or directory" for a file that plainly
# exists, which is a genuinely confusing way to spend an afternoon.
RUN CGO_ENABLED=0 GOOS=linux go build \
    -trimpath \
    -ldflags "-s -w \
      -X github.com/scnplt/devmon-agent/internal/version.Version=${VERSION} \
      -X github.com/scnplt/devmon-agent/internal/version.Commit=${COMMIT} \
      -X github.com/scnplt/devmon-agent/internal/version.BuildTime=${BUILD_TIME}" \
    -o /out/devmon-agent ./cmd/devmon-agent

# `devmon` is the documented short name for docker exec (`docker exec <name>
# devmon device list`). It has to be staged as a symlink inside a directory:
# COPY of a single symlink dereferences it, which would duplicate the whole
# binary in the final layer, while symlinks inside a copied directory are
# preserved. The link target is relative so it resolves at /usr/local/bin too.
RUN mkdir -p /out/bin \
    && cp /out/devmon-agent /out/bin/devmon-agent \
    && ln -s devmon-agent /out/bin/devmon

# The default DEVMON_STATE_DIR (internal/config/config.go), staged here so the
# final stage can COPY it in with the right owner. distroless has no shell, so
# `RUN mkdir` is not available there and this is the only way to put a directory
# into the final image. 0700 because that directory holds the CA private key.
RUN mkdir -m 0700 -p /out/state

# No ca-certificates layer: the agent makes no outbound TLS connections, and
# distroless/static already carries a bundle if a later phase needs one.
FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

COPY --from=build /out/bin/ /usr/local/bin/

# Pre-created and owned by the nonroot UID. UID 65532 cannot MkdirAll under a
# root-owned /var, so without this a bare `docker run` with no bind mount dies
# at startup with a permission-denied that reads as an agent fault. A bind mount
# over this path — what both compose files do — simply takes precedence.
COPY --from=build --chown=65532:65532 /out/state /var/lib/devmon

USER nonroot:nonroot
EXPOSE 8443

# The exec form with an absolute path is mandatory: distroless/static has no
# shell, so the shell form of CMD/HEALTHCHECK never runs there. `health`
# (cmd/devmon-agent/health.go) exists specifically to give this instruction
# something it can invoke without a shell or curl. --timeout=5s comfortably
# exceeds the subcommand's own 3-second client timeout, so a slow-but-alive
# listener is reported by the subcommand's own readable message rather than
# by Docker's generic timeout kill.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/usr/local/bin/devmon-agent", "health"]

ENTRYPOINT ["/usr/local/bin/devmon-agent"]
