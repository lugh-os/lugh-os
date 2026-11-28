# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2154,SC2034
# Sourced by build-shell.sh and build-greeter.sh (after $root is set): the
# trixie Qt toolchain image `make hello` uses (tests/toolchain/Containerfile).
# Sets engine, image (built on first use) and owner (who /src/out is chowned
# back to: rootless podman maps container root to the caller, docker does not).
engine="${CONTAINER_ENGINE:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}"
image="localhost/lugh-hello-env:$(sha256sum "$root/tests/toolchain/Containerfile" | cut -c1-12)"
"$engine" image inspect "$image" >/dev/null 2>&1 \
  || "$engine" build -t "$image" -f "$root/tests/toolchain/Containerfile" "$root/tests/toolchain"
if [[ "$engine" == podman && "$(id -u)" != 0 ]]; then owner=0:0; else owner="$(id -u):$(id -g)"; fi
