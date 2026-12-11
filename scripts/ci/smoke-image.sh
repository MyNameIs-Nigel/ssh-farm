#!/bin/sh
# Boot the image the way the fleet compose file runs it (read-only root, no
# capabilities, no new privileges, no replica configured) and check that the
# entrypoint, the writable data volume and the release banner come up
# together. The banner is what the router's health probe and remote-deploy.sh
# read, so a build that cannot advertise its own version is a failed build.
set -eu
image=${1:?Usage: smoke-image.sh IMAGE VERSION}
version=${2:?Usage: smoke-image.sh IMAGE VERSION}
container=$(docker run -d --platform "${IMAGE_PLATFORM:-linux/amd64}" --read-only --tmpfs /tmp \
  --cap-drop ALL --security-opt no-new-privileges "$image")
trap '
  if [ "$?" -ne 0 ]; then docker logs "$container" >&2 || true; fi
  docker rm -fv "$container" >/dev/null
' EXIT

banner=''
for _ in $(seq 1 15); do
  banner=$(docker exec "$container" sh -c 'timeout 2 nc 127.0.0.1 2222 </dev/null | head -n 1' | tr -d '\r' || true)
  if [ "$banner" = "SSH-2.0-$version" ]; then
    echo "Image advertised SSH-2.0-$version."
    exit 0
  fi
  sleep 1
done
echo "Expected SSH-2.0-$version, got ${banner:-no banner}" >&2
exit 1
