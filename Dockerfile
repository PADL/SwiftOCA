# Official swift.org image (multi-arch, so the build is native on amd64 and arm64),
# pinned by the digest of its manifest list. Update the tag and digest together.
FROM swift:6.4-noble@sha256:2bc2056cd84d930f86b8a292858f7696b0e469e95d06cd74f4a542666dd32222 AS base

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get -q update && \
    apt-get -q install -y liburing-dev libavahi-compat-libdnssd-dev libavahi-client-dev libssl-dev && \
    rm -rf /var/lib/apt/lists/*

FROM base AS build

COPY . /var/src
WORKDIR /var/src
RUN swift build
