# Use it as: docker run --rm --init --ipc=host -v <this folder>:/budget:ro -v <store-dir>:/home/node/.pki/nssdb <image> /budget/check.sh <address>
# Reason: Debian's Chromium is not pinned, so it gets Debian's security updates.
# Reason: the pipeline passes the day's date as UPGRADE_DAY, so the upgrade step runs again once a day instead of Docker reusing an older result.
# Reason: the image never needs npm after the install, and the libraries npm bundles would only bring scan findings.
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
