#! /bin/bash

set -e

VERSION="2.0.15"

source ./pika-build-config.sh

echo "$PIKA_BUILD_ARCH" > pika-build-arch

cd ./falcond

# Get build deps
apt-get build-dep ./ -y

# The archive's zig has moved on to a version the sources do not build with.
ZIG="zig-x86_64-linux-0.16.0"
curl -fsSLO "https://ziglang.org/download/0.16.0/$ZIG.tar.xz"
echo "70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00  $ZIG.tar.xz" | sha256sum -c
tar -xf "$ZIG.tar.xz" -C /opt
rm "$ZIG.tar.xz"
export PATH="/opt/$ZIG:$PATH"

# Build package
LOGNAME=root dh_make --createorig -y -l -p falcond_"$VERSION" || echo "dh-make: Ignoring Last Error"
dpkg-buildpackage --no-sign

# Move the debs to output
cd ../
mkdir -p ./output
mv ./*.deb ./output/
