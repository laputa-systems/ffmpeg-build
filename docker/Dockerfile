# The fleet Alpine root ships no OpenSSL; owned tools supply CMake, Git, Python and gluon (Meson and Ninja).
FROM --platform=linux/amd64 oci.17166969.xyz/fleet/alpine@sha256:2d75a80170d9754876d0afe00242df944d95f78d69098c39b1651fcb5aa789c4 AS alpine-amd64
FROM --platform=linux/arm64 oci.17166969.xyz/fleet/alpine@sha256:2d75a80170d9754876d0afe00242df944d95f78d69098c39b1651fcb5aa789c4 AS alpine-arm64
FROM oci.17166969.xyz/owned-tools@sha256:34f326ac32264fd3561f4133fc887d8fba20cec52f2d7eb75e68f5a0defffbf9 AS owned-tools

FROM alpine-amd64 AS gluon-amd64
ADD --checksum=sha256:1c3eed74414f2f3e6e8cce68f564005bc0413735d9c6d184d5d80b25d8150e95 https://github.com/laputa-systems/gluon/releases/download/release-fca5e0e6f60f4d779bc74bdb14bf84581aae0aa2/gluon-x86_64-unknown-linux-musl.tar.xz /gluon.tar.xz
FROM alpine-arm64 AS gluon-arm64
ADD --checksum=sha256:7fdf7d4a531247718e2afd10d79cc7bc1cacc7ae20fd496892e1302cc1a1965e https://github.com/laputa-systems/gluon/releases/download/release-fca5e0e6f60f4d779bc74bdb14bf84581aae0aa2/gluon-aarch64-unknown-linux-musl.tar.xz /gluon.tar.xz

ARG TARGETARCH
FROM gluon-${TARGETARCH} AS gluon

FROM alpine-${TARGETARCH} AS build
# The native x86_64 play-sdk CI gate exercises dav1d's NASM generation in this stage.
# libva-dev's X11 dependencies bring Alpine's Python and OpenSSL, so only its headers and
# pkg-config files are unpacked, over the installed libva.
RUN apk add --no-cache \
        bash build-base binutils curl diffutils file linux-headers nasm perl \
        pkgconf tar xz bzip2 \
        libva libdrm-dev \
 && apk fetch --no-cache --output /tmp libva-dev \
 && apk extract --destination / /tmp/libva-dev-*.apk \
 && rm /tmp/libva-dev-*.apk
COPY --from=owned-tools /opt/laputa/cmake /opt/laputa/cmake
COPY --from=gluon /gluon.tar.xz /tmp/gluon.tar.xz
RUN mkdir -p /opt/laputa/gluon && tar -xJf /tmp/gluon.tar.xz -C /opt/laputa/gluon && rm /tmp/gluon.tar.xz
COPY --from=owned-tools /opt/laputa/git /opt/laputa/git
COPY --from=owned-tools /opt/laputa/cpython /opt/laputa/cpython
ENV PATH=$PATH:/opt/laputa/cmake/bin:/opt/laputa/gluon:/opt/laputa/git/bin:/opt/laputa/cpython/bin
WORKDIR /work

FROM alpine-${TARGETARCH} AS fixtures
RUN apk add --no-cache bash curl file
WORKDIR /work

FROM alpine-${TARGETARCH} AS runtime
RUN apk add --no-cache bash curl file

FROM runtime AS runtime-libva
RUN apk add --no-cache libva
