# Build environment: the same Ubuntu 24.04 (x86-64) the work was done on.
# On an Apple-silicon Mac it runs under Rosetta; see docs/dev/SETUP-MAC.md.
FROM --platform=linux/amd64 ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
RUN sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential git ca-certificates curl wget python3 python3-pip python3-venv \
      gcc-9-arm-linux-gnueabi binutils-arm-linux-gnueabi \
      bc bison flex libssl-dev libncurses-dev kmod cpio zstd xz-utils bzip2 file \
      rustc-1.91 cargo-1.91 rust-1.91-src \
      dpkg-dev dosfstools mtools \
      ninja-build meson pkg-config libglib2.0-dev libpixman-1-dev libslirp-dev \
 && pip3 install --break-system-packages pyelftools==0.33 capstone==5.0.9 cryptography \
 && ln -s /usr/bin/arm-linux-gnueabi-gcc-9 /usr/local/bin/arm-linux-gnueabi-gcc \
 && rm -rf /var/lib/apt/lists/*

# Ubuntu's libnl3 patches touch Makefile.am, so its build reruns automake.
# The emulator's QEMU (arm target) needs libfdt; its build may not download it.
# The emulator's glibc-linked guest shims need the ARM C library headers.
RUN apt-get update \
 && apt-get install -y --no-install-recommends automake autoconf libtool libfdt-dev libc6-dev-armel-cross \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /work
