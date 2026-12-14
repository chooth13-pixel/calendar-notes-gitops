# The Lighthouse CI image that checks the web app's load-time budget. The pipeline builds it on this machine and never pushes it.
# Use it as: docker run --rm --init --ipc=host -v <this folder>:/budget:ro -v <store-dir>:/home/node/.pki/nssdb <image> /budget/check.sh <address>
# It is built here instead of using the public Lighthouse CI image, because that one sits on an older Debian with tools the check never uses, such as git, ssh and wget, and its scan shows many high findings with no fix. This one holds only Node, Lighthouse CI, Debian's Chromium, and NSS's certutil (libnss3-tools), which the pipeline uses to make the test browsers' trust store from the https certificate (see scripts/pipeline.sh).
# The Lighthouse CI version below is pinned, and it pins its own Lighthouse version. Debian's Chromium gets Debian's security updates.
# The pipeline passes the day's date as UPGRADE_DAY, so the step below runs again once a day instead of Docker reusing an older result, and each day's first build picks up Debian's newest fixes. The base image's own packages are upgraded first for the same reason.
# npm, npx and npm's cache are removed once Lighthouse CI is installed, because the image never needs them again, and the libraries npm bundles would only bring scan findings.
# The label lets the pipeline remove older builds of this image.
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
