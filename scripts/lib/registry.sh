#!/usr/bin/env bash
#
# Helpers for the local image registry, shared by pipeline.sh and promote.sh:
# - list a repository's versions
# - read a version's fingerprint
# - remove an image or one version's name
# - free the disk space of removed images
# Use it as: source scripts/lib/registry.sh   (from the repo folder, after the script moves there)
# It needs curl, and Docker to free disk space. DOCKER can name another docker, such as a copy that is not on the PATH.
# Its script conventions are in SCRIPTS.md.

# The local image registry, the start of every app's repository name in it, and the container it runs in. An app's image is calendar-notes-<app>, and its test image calendar-notes-<app>-e2e.
readonly registry="localhost:5001"
# Reason: ShellCheck reads this file on its own, and only the scripts that source it use app_prefix.
# shellcheck disable=SC2034
readonly app_prefix="calendar-notes-"
readonly registry_container="calendar-notes-registry"

# The docker to use. DOCKER can name another one, such as a copy that is not on the PATH.
readonly docker="${DOCKER:-docker}"

# Reason: the registry answers with a version's fingerprint only for a kind it is asked for by name.
readonly manifest_kinds="application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"

# registry_versions: prints each version the registry holds for a repository, one per line, or nothing when it holds none.
# Reason: the registry answers {"name":"<repository>","tags":["<version>",...]}, and sed and tr keep only the versions, so no JSON tool is needed.
# Use it as: registry_versions "<repository>"
registry_versions() {
  local repository=$1
  curl -sf "http://$registry/v2/$repository/tags/list" | sed -nE 's/.*"tags":\[([^]]*)\].*/\1/p' | tr -d '"' | tr ',' '\n' | sed '/^$/d'
}

# registry_fingerprint: prints the fingerprint of one version of a repository, or nothing when the registry doesn't hold it.
# Use it as: registry_fingerprint "<repository>" "<version>"
registry_fingerprint() {
  local repository=$1 version=$2
  curl -sfI -H "Accept: $manifest_kinds" "http://$registry/v2/$repository/manifests/$version" | tr -d '\r' | sed -nE 's/^[Dd]ocker-[Cc]ontent-[Dd]igest:[[:space:]]*//p'
}

# registry_remove: removes one image from the registry by its repository and fingerprint. Every version on that image goes with it.
# Use it as: registry_remove "<repository>" "<fingerprint>"
registry_remove() {
  local repository=$1 digest=$2
  curl -sf -X DELETE "http://$registry/v2/$repository/manifests/$digest" > /dev/null || {
    echo "Could not remove $repository image $digest."; return 1
  }
  echo "Removed $repository image $digest."
}

# registry_remove_name: removes one version's name from a repository, and leaves its image, which an earlier version names too.
# Use it as: registry_remove_name "<repository>" "<version>"
registry_remove_name() {
  local repository=$1 version=$2
  curl -sf -X DELETE "http://$registry/v2/$repository/manifests/$version" > /dev/null || {
    echo "Could not remove the name $repository:$version."; return 1
  }
  echo "Removed the name $repository:$version. Its image stays."
}

# registry_free_space: frees the disk space of removed images, inside the registry's container.
# It removes only the layers that no image points to, so every image that stays is kept.
# Reason: the registry logs every layer it looks at, so its log is shown only when it fails.
registry_free_space() {
  local log
  log=$("$docker" exec "$registry_container" registry garbage-collect /etc/distribution/config.yml 2>&1) || {
    printf '%s\n' "$log"
    echo "Could not free the disk space."; return 1
  }
  echo "Disk space freed."
  # Reason: the running registry keeps the removed layers in its memory, so a later push of the same image would skip uploading them and the image would fail to pull; a restart clears that memory.
  log=$("$docker" restart "$registry_container" 2>&1) || {
    printf '%s\n' "$log"
    echo "Could not restart the registry."; return 1
  }
  echo "Registry restarted."
}
