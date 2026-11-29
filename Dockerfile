# syntax=docker/dockerfile:1.7

#############################################
# Stage 1: Builder (Compiles Unbound on Ubuntu for glibc compatibility)
#############################################
FROM ubuntu:24.04 AS unbound_builder

ARG UNBOUND_URL="https://nlnetlabs.nl/downloads/unbound/unbound-latest.tar.gz"
ARG TARGETARCH

WORKDIR /build

# Install build dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    libssl-dev \
    libexpat1-dev \
    libhiredis-dev \
    libevent-dev \
    libcap-dev \
    perl \
    linux-headers-generic \
    wget \
    && rm -rf /var/lib/apt/lists/*

# Compile Unbound from source with hiredis (cachedb) support
RUN set -eux; \
    wget "${UNBOUND_URL}" -O unbound.tar.gz; \
    mkdir src; \
    tar -xzf unbound.tar.gz --strip-components=1 -C src; \
    cd src; \
    ./configure \
        --prefix=/usr \
        --sysconfdir=/etc \
        --localstatedir=/var \
        --with-libhiredis \
        --with-libexpat=/usr \
        --with-libevent \
        --enable-cachedb \
        --disable-flto \
        --disable-shared \
        --with-pthreads; \
    make -j$(nproc); \
    make install DESTDIR=/build/install

#############################################
# Stage 2: Download AdGuard Home
#############################################
FROM ubuntu:24.04 AS agh_downloader

ARG AGH_VERSION=latest
ARG TARGETARCH

WORKDIR /build

RUN apt-get update && apt-get install -y --no-install-recommends wget ca-certificates jq \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    if [ "${AGH_VERSION}" = "latest" ]; then \
        VERSION=$(wget -qO- https://api.github.com/repos/AdguardTeam/AdGuardHome/releases/latest | jq -r .tag_name); \
    else \
        VERSION="${AGH_VERSION}"; \
    fi; \
    ARCH="${TARGETARCH}"; \
    echo "Downloading AdGuard Home version: ${VERSION} for ${ARCH}"; \
    URL="https://github.com/AdguardTeam/AdGuardHome/releases/download/${VERSION}/AdGuardHome_linux_${ARCH}.tar.gz"; \
    echo "URL: ${URL}"; \
    wget --timeout=30 -O /build/AdGuardHome.tar.gz "${URL}" || { echo "Download failed"; exit 1; }; \
    mkdir -p /build/agh && \
    tar -xzf /build/AdGuardHome.tar.gz -C /build/agh && \
    ls -la /build/agh

#############################################
# Stage 3: Build KeyDB
#############################################
FROM ubuntu:24.04 AS keydb_builder

ARG TARGETARCH

WORKDIR /build

# Install build dependencies for KeyDB
RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    ca-certificates \
    build-essential \
    cmake \
    nasm \
    autoconf \
    automake \
    libtool \
    pkg-config \
    uuid-dev \
    libcurl4-openssl-dev \
    libbz2-dev \
    zlib1g-dev \
    libsnappy-dev \
    liblz4-dev \
    libzstd-dev \
    libgflags-dev \
    tcl \
    tcl-tls \
    libssl-dev \
    libatomic1 \
    dos2unix \
    && rm -rf /var/lib/apt/lists/*

# Clone KeyDB at build time.
# NOTE: keydb-source is a gitlink without a .gitmodules entry, so a plain
# `COPY keydb-source` yields an empty directory in CI and the build fails.
# Cloning here makes the image reproducible from a clean checkout.
ARG KEYDB_REPO="https://github.com/Snapchat/KeyDB.git"
ARG KEYDB_COMMIT=""
RUN git clone "${KEYDB_REPO}" /build/keydb && \
    cd /build/keydb && \
    if [ -n "${KEYDB_COMMIT}" ]; then (git checkout "${KEYDB_COMMIT}" || echo "WARN: could not checkout ${KEYDB_COMMIT}, using default branch"); fi && \
    git submodule update --init --recursive && \
    find . -path ./.git -prune -o -type f \
      \( -name "*.sh" -o -name "Makefile*" -o -name "*.mk" -o -name "configure*" -o -name "*.in" -o -name "*.asm" \) \
      -exec dos2unix {} + \
    && chmod +x src/mkreleasehdr.sh && \
    if [ "${TARGETARCH}" = "amd64" ]; then MARCH="-march=x86-64-v3"; else MARCH=""; fi && \
    make BUILD_TLS=yes MALLOC=jemalloc -j$(nproc) \
        STD="-std=c++23" \
        KEYDB_CFLAGS="-O3 ${MARCH}" \
        KEYDB_CXXFLAGS="-O3 ${MARCH} -include cstdint" \
        KEYDB_LDFLAGS="-static-libstdc++ -static-libgcc"

#############################################
# Stage 4: Runtime (KeyDB + Unbound + AdGuard)
#############################################
FROM ubuntu:24.04 AS runtime_base

ARG TARGETARCH

# Explicitly run as root for package management
USER root

# Install runtime dependencies (Ubuntu 24.04 noble)
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    libevent-2.1-7t64 \
    libhiredis1.1.0 \
    libexpat1 \
    libcap2 \
    openssl \
    tini \
    netcat-openbsd \
    libstdc++6 \
    libgcc-s1 \
    passwd \
    libcurl4-openssl-dev \
    libbz2-dev \
    zlib1g-dev \
    libsnappy-dev \
    liblz4-dev \
    libzstd-dev \
    libgflags-dev \
    libatomic1 \
    tcl \
    tcl-tls \
    libssl-dev \
    && rm -rf /var/lib/apt/lists/*

# Create tini symlink if needed
RUN ln -sf /usr/bin/tini /sbin/tini

# Create Unbound user and necessary directories
RUN groupadd --system unbound && useradd --system --gid unbound --no-create-home --shell /usr/sbin/nologin unbound \
    && mkdir -p /etc/unbound/var /config /config/keydb /config/keydb/data /config/unbound /config/unbound/unbound.conf.d /config/AdGuardHome /opt/adguardhome/work \
    && chown -R unbound:unbound /etc/unbound

# Copy KeyDB from builder
COPY --from=keydb_builder /build/keydb/src/keydb-server /usr/local/bin/keydb-server
COPY --from=keydb_builder /build/keydb/src/keydb-cli /usr/local/bin/keydb-cli
COPY --from=keydb_builder /build/keydb/src/keydb-benchmark /usr/local/bin/keydb-benchmark
COPY --from=keydb_builder /build/keydb/src/keydb-check-rdb /usr/local/bin/keydb-check-rdb
COPY --from=keydb_builder /build/keydb/src/keydb-check-aof /usr/local/bin/keydb-check-aof
COPY --from=keydb_builder /build/keydb/src/keydb-sentinel /usr/local/bin/keydb-sentinel
COPY --from=keydb_builder /build/keydb/src/keydb-diagnostic-tool /usr/local/bin/keydb-diagnostic-tool

# Create keydb symlink for compatibility
RUN ln -sf /usr/local/bin/keydb-server /usr/local/bin/keydb

# Copy compiled Unbound from builder
COPY --from=unbound_builder /build/install/usr/sbin/unbound /usr/sbin/unbound
COPY --from=unbound_builder /build/install/usr/sbin/unbound-anchor /usr/sbin/unbound-anchor
COPY --from=unbound_builder /build/install/usr/sbin/unbound-checkconf /usr/sbin/unbound-checkconf
COPY --from=unbound_builder /build/install/usr/sbin/unbound-control /usr/sbin/unbound-control
COPY --from=unbound_builder /build/install/usr/sbin/unbound-host /usr/sbin/unbound-host
COPY --from=unbound_builder /build/install/usr/lib/libunbound.so* /usr/lib/

# Copy AdGuard Home binary
COPY --from=agh_downloader /build/agh/AdGuardHome/AdGuardHome /opt/AdGuardHome/AdGuardHome

# Copy configuration files and entrypoint
COPY config/ /config_default
COPY entrypoint.sh /entrypoint.sh
COPY generate-unbound-config.sh /usr/local/bin/generate-unbound-config.sh
RUN chmod +x /entrypoint.sh /usr/local/bin/generate-unbound-config.sh

# Expose required ports
EXPOSE 53/tcp 53/udp 67/udp 68/udp 80/tcp 443/tcp 443/udp \
       853/tcp 853/udp 3000/tcp 3000/udp 5443/tcp 5443/udp \
       6060/tcp 5053 784/udp 3002/tcp

# Set configuration environment variable
ENV XDG_CONFIG_HOME=/config

# Use tini as init process for proper signal handling
ENTRYPOINT ["/sbin/tini", "--", "/entrypoint.sh"]