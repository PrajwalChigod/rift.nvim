# The JS fixture's shape on TypeScript 5: a Node dev image with the
# project's dependencies installed into /src/node_modules, which the suite
# then puts on a **named volume**.
#
# TypeScript 5 is the point. `tsc --lsp` arrived in 7, so rift's version
# rule gives this project `ts_ls`, which runs the project's own `tsserver`
# from that volume: the assertion that matters is that it is 5.8.3 that
# runs, not a TypeScript of the server's own.
FROM node:22

WORKDIR /src
COPY package.json ./
RUN npm install --no-audit --no-fund
