# The fleet Alpine root ships no OpenSSL; Python comes from the owned-tools CPython.
FROM --platform=linux/amd64 oci.17166969.xyz/fleet/alpine@sha256:86feb33181ae5039b3c7ac006002538dec1903de00931dddf1340f470c542bf2 AS alpine-amd64
FROM --platform=linux/arm64 oci.17166969.xyz/fleet/alpine@sha256:753349961c3a5f8d25f5fb6711bb257ba3d945242d08a1542c46c70c27c958c7 AS alpine-arm64
FROM oci.17166969.xyz/owned-tools@sha256:df23a1a8a44386afea9a5c5325809f2dfb4c6657021a7c8eb839a435354015cb AS owned-tools

ARG TARGETARCH
FROM alpine-${TARGETARCH} AS build
RUN apk add --no-cache \
        bash build-base binutils curl diffutils file linux-headers nasm perl \
        pkgconf tar xz bzip2 \
        libva-dev libdrm-dev
COPY --from=owned-tools /opt/laputa/cpython /opt/laputa/cpython
COPY --from=owned-tools /opt/laputa/cmake /opt/laputa/cmake
COPY --from=owned-tools /opt/laputa/gluon /opt/laputa/gluon
COPY --from=owned-tools /opt/laputa/git /opt/laputa/git
ENV PATH=/opt/laputa/cpython/bin:$PATH:/opt/laputa/cmake/bin:/opt/laputa/gluon:/opt/laputa/git/bin
WORKDIR /work

FROM alpine-${TARGETARCH} AS fixtures
RUN apk add --no-cache bash file
COPY --from=owned-tools /opt/laputa/cpython /opt/laputa/cpython
ENV PATH=/opt/laputa/cpython/bin:$PATH
WORKDIR /work

FROM alpine-${TARGETARCH} AS runtime
RUN apk add --no-cache bash file
COPY --from=owned-tools /opt/laputa/cpython /opt/laputa/cpython
ENV PATH=/opt/laputa/cpython/bin:$PATH

FROM runtime AS runtime-libva
RUN apk add --no-cache libva
