#!/bin/bash
# Refreshes the trails site container with the newest image on DockerHub.
# Run by webhook when GitHub reports the image build finished, or by hand to test.

IMAGE="tw0s41nt/project6-site:latest"
CONTAINER="trails-site"

echo "[$(date '+%F %T')] Refresh started"

# 1. Stop and remove the old container (|| true so a missing container isn't an error)
docker stop "$CONTAINER" 2>/dev/null || true
docker rm "$CONTAINER" 2>/dev/null || true

# 2. Pull the newest image tagged latest
if ! docker pull "$IMAGE"; then
    echo "[$(date '+%F %T')] Pull failed, nothing started" >&2
    exit 1
fi

# 3. Run a new container: detached, restarts when Docker starts after a reboot
docker run -d \
    --name "$CONTAINER" \
    --restart always \
    -p 80:80 \
    "$IMAGE"

echo "[$(date '+%F %T')] Refresh finished, now running:"
docker ps --filter "name=$CONTAINER"
