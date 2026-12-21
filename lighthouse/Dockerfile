# The Lighthouse CI image that checks the web app's load-time budget. The pipeline builds it on this machine and never pushes it.
# Use it as: docker run --rm --init --ipc=host -v <this folder>:/budget:ro -v <store-dir>:/home/node/.pki/nssdb <image> /budget/check.sh <address>
# It holds only:
# - Node
# - Lighthouse CI
# - Debian's Chromium
# - NSS's certutil (libnss3-tools), which the pipeline uses to make the test browsers' trust store from the https certificate (see scripts/pipeline.sh).
# Reason: the public Lighthouse CI image sits on an older Debian with tools the check never uses, such as git, ssh and wget, and its scan shows many high findings with no fix, so this image is built here instead.
# The Lighthouse CI version below is pinned, and it pins its own Lighthouse version.
# Reason: Debian's Chromium is not pinned, so it gets Debian's security updates.
# Reason: the pipeline passes the day's date as UPGRADE_DAY, so the step below runs again once a day instead of Docker reusing an older result, and each day's first build picks up Debian's newest fixes. The base image's own packages are upgraded first for the same reason.
# Reason: the image never needs npm, npx or npm's cache once Lighthouse CI is installed, and the libraries npm bundles would only bring scan findings, so they are removed.
# Reason: the label lets the pipeline remove older builds of this image.
FROM node:24-trixie-slim
LABEL calendar-notes.image="lighthouse"
ARG UPGRADE_DAY
ENV CHROME_PATH=/usr/bin/chromium
RUN apt-get update \
  && apt-get upgrade -y \
  && apt-get install -y --no-install-recommends chromium libnss3-tools \
  && npm install --global --no-audit --no-fund @lhci/cli@0.17.0 \
  && rm -rf /var/lib/apt/lists/* \
  && rm -rf /usr/local/lib/node_modules/npm /usr/local/bin/npm /usr/local/bin/npx /root/.npm
USER node
WORKDIR /home/node
