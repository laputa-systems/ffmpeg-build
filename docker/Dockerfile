# The fleet Alpine root ships no OpenSSL; owned tools supply CMake, Git and gluon (Meson and Ninja).
FROM --platform=linux/amd64 oci.17166969.xyz/fleet/alpine@sha256:86feb33181ae5039b3c7ac006002538dec1903de00931dddf1340f470c542bf2 AS alpine-amd64
FROM --platform=linux/arm64 oci.17166969.xyz/fleet/alpine@sha256:753349961c3a5f8d25f5fb6711bb257ba3d945242d08a1542c46c70c27c958c7 AS alpine-arm64
FROM oci.17166969.xyz/owned-tools@sha256:cd325e1e2ad50b6361cab193506fd569072ed7d5cdf0709fb941b918c639efcf AS owned-tools

FROM alpine-amd64 AS gluon-amd64
ADD --checksum=sha256:1c3eed74414f2f3e6e8cce68f564005bc0413735d9c6d184d5d80b25d8150e95 https://github.com/laputa-systems/gluon/releases/download/release-fca5e0e6f60f4d779bc74bdb14bf84581aae0aa2/gluon-x86_64-unknown-linux-musl.tar.xz /gluon.tar.xz
FROM alpine-arm64 AS gluon-arm64
ADD --checksum=sha256:7fdf7d4a531247718e2afd10d79cc7bc1cacc7ae20fd496892e1302cc1a1965e https://github.com/laputa-systems/gluon/releases/download/release-fca5e0e6f60f4d779bc74bdb14bf84581aae0aa2/gluon-aarch64-unknown-linux-musl.tar.xz /gluon.tar.xz

ARG TARGETARCH
FROM gluon-${TARGETARCH} AS gluon

FROM alpine-${TARGETARCH} AS build
RUN apk add --no-cache \
        bash build-base binutils ca-certificates curl diffutils file linux-headers nasm perl \
        pkgconf tar xz bzip2 \
        libva-dev libdrm-dev
COPY --from=owned-tools /opt/laputa/cmake /opt/laputa/cmake
COPY --from=gluon /gluon.tar.xz /tmp/gluon.tar.xz
RUN mkdir -p /opt/laputa/gluon && tar -xJf /tmp/gluon.tar.xz -C /opt/laputa/gluon && rm /tmp/gluon.tar.xz
COPY --from=owned-tools /opt/laputa/git /opt/laputa/git
ENV PATH=$PATH:/opt/laputa/cmake/bin:/opt/laputa/gluon:/opt/laputa/git/bin
WORKDIR /work

FROM alpine-${TARGETARCH} AS fixtures
RUN apk add --no-cache bash ca-certificates curl file
WORKDIR /work

FROM alpine-${TARGETARCH} AS runtime
RUN apk add --no-cache bash ca-certificates curl file

FROM runtime AS runtime-libva
RUN apk add --no-cache libva
