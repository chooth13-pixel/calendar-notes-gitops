# The images the real stack names, shared by pipeline.sh and scan-review.sh.
# Source it from the repo folder, after setting kubectl and yq to the tools to use, and after sourcing scripts/lib/registry.sh.

# image_names: reads built YAML and prints the value of every "image" key, one per line. Only text values count, because a chart setting can name an image with nested fields instead.
# Use it as: "$kubectl" kustomize <folder> | image_names
image_names() {
  "$yq" eval --no-doc '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' -
}

# third_party_images: prints every third-party image the real stack names, once each, sorted, without the app images, which app_images lists. It fails when a file does not build.
third_party_images() {
  local images
  images=$("$kubectl" kustomize prod | image_names) || return 1
  grep -v "^$registry/$app_prefix" <<< "$images" | sort -u
}

# app_images: prints each app image the real stack pins, by its version, such as "localhost:5001/calendar-notes-web:1.0.41", then its test image at the same version, which is followed by " --ignore-unfixed", as only its findings with a fix are scanned for. It fails when a file does not build.
app_images() {
  local images
  images=$("$kubectl" kustomize prod | image_names) || return 1
  sed -nE "s#^($registry/$app_prefix[^:@]+):([^@]+)(@.+)?\$#\1 \2#p" <<< "$images" | sort -u \
    | awk '{ print $1 ":" $2; print $1 "-e2e:" $2 " --ignore-unfixed" }'
}
