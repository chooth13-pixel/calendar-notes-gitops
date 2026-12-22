# shellcheck shell=bash
: "${kubectl:?}" "${yq:?}" "${registry:?}" "${app_prefix:?}"

image_names() {
  "$yq" eval --no-doc '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' -
}

third_party_images() {
  local images
  images=$("$kubectl" kustomize prod | image_names) || return 1
  grep -v "^$registry/$app_prefix" <<< "$images" | sort -u
}

app_images() {
  local images
  images=$("$kubectl" kustomize prod | image_names) || return 1
  sed -nE "s#^($registry/${app_prefix}[^:@]+):([^@]+)(@.+)?\$#\1 \2#p" <<< "$images" | sort -u \
    | awk '{ print $1 ":" $2; print $1 "-e2e:" $2 }'
}
