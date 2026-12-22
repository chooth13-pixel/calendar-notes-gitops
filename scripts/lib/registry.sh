#!/usr/bin/env bash

readonly registry="localhost:5001"
# Reason: ShellCheck reads this file on its own, and only the scripts that source it use app_prefix.
# shellcheck disable=SC2034
readonly app_prefix="calendar-notes-"
readonly registry_container="calendar-notes-registry"

readonly docker="${DOCKER:-docker}"

# Reason: the registry answers with a version's fingerprint only for a kind it is asked for by name.
readonly manifest_kinds="application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"

registry_versions() {
  local repository=$1
  curl -sf "http://$registry/v2/$repository/tags/list" | sed -nE 's/.*"tags":\[([^]]*)\].*/\1/p' | tr -d '"' | tr ',' '\n' | sed '/^$/d'
}

registry_fingerprint() {
  local repository=$1 version=$2
  curl -sfI -H "Accept: $manifest_kinds" "http://$registry/v2/$repository/manifests/$version" | tr -d '\r' | sed -nE 's/^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*//p'
}

registry_remove() {
  local repository=$1 digest=$2
  curl -sf -X DELETE "http://$registry/v2/$repository/manifests/$digest" > /dev/null || {
    echo "Could not remove $repository image $digest."; return 1
  }
  echo "Removed $repository image $digest."
}

registry_remove_name() {
  local repository=$1 version=$2
  curl -sf -X DELETE "http://$registry/v2/$repository/manifests/$version" > /dev/null || {
    echo "Could not remove the name $repository:$version."; return 1
  }
  echo "Removed the name $repository:$version. Its image stays."
}

registry_free_space() {
  local log
  log=$("$docker" exec "$registry_container" registry garbage-collect /etc/distribution/config.yml 2>&1) || {
    printf '%s\n' "$log"
    echo "Could not free the disk space."; return 1
  }
  echo "Disk space freed."
  # Reason: without a restart, the running registry still remembers the removed layers, so a later push of the same image would skip uploading them and the image would fail to pull.
  log=$("$docker" restart "$registry_container" 2>&1) || {
    printf '%s\n' "$log"
    echo "Could not restart the registry."; return 1
  }
  echo "Registry restarted."
}
