# A Node dev image with the project's dependencies already installed into
# /src/node_modules.
#
# The suite then starts the container with a **named volume** over that path,
# which is the shape this suite exists to test: `--volumes-from` brings the
# volume into the tooling container at the app's path (`/src/node_modules`),
# not under the project's host path, so the adapter has to mount it a second
# time. The install lives in the image, so the volume is populated from it on
# first use and the host never needs a `node_modules` at all.
FROM node:22

WORKDIR /src
COPY package.json ./
RUN npm install --no-audit --no-fund
