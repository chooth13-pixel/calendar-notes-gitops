# The images the real stack names, shared by pipeline.sh and scan-review.sh.
# Source it from the repo folder, after setting kubectl and yq to the tools to use, and after sourcing scripts/lib/registry.sh.

# image_names: reads built YAML and prints the value of every "image" key, one per line. Only text values count, because a chart setting can name an image with nested fields instead.
# Use it as: "$kubectl" kustomize <folder> | image_names
image_names() {
  "$yq" eval --no-doc '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' -
}

# third_party_images: prints every third-party image the real stack names, once each, sorted, without the app images, which their own pipelines scan. It fails when a file does not build.
third_party_images() {
  local images
  images=$("$kubectl" kustomize prod | image_names) || return 1
  grep -v "^$registry/$app_prefix" <<< "$images" | sort -u
}
