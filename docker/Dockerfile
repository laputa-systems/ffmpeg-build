FROM --platform=linux/amd64 alpine@sha256:266f29255458134745f2bf588cb23ed1ed1768b96ff2580a05d70a8aba59e145 AS alpine-amd64
FROM --platform=linux/arm64 alpine@sha256:42d86a3173522de4786cfba0b5d631dbadb3d03a86d218dafb070dafd9809c7e AS alpine-arm64
FROM oci.17166969.xyz/owned-tools@sha256:be78618c72ffc8bba93ab4cab1ed965372d6a58050f749af1258f486513c2021 AS owned-tools

ARG TARGETARCH
FROM alpine-${TARGETARCH} AS build
RUN apk add --no-cache \
        bash build-base binutils curl diffutils file git linux-headers nasm perl \
        pkgconf python3 tar xz bzip2 \
        libva-dev libdrm-dev
COPY --from=owned-tools /opt/laputa/cmake /opt/laputa/cmake
COPY --from=owned-tools /opt/laputa/gluon /opt/laputa/gluon
ENV PATH=$PATH:/opt/laputa/cmake/bin:/opt/laputa/gluon
WORKDIR /work

FROM alpine-${TARGETARCH} AS fixtures
RUN apk add --no-cache bash file python3
WORKDIR /work

FROM alpine-${TARGETARCH} AS runtime
RUN apk add --no-cache bash file python3

FROM runtime AS runtime-libva
RUN apk add --no-cache libva
