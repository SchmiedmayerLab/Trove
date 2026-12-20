#
# This source file is part of the Trove open-source project
#
# SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
#
# SPDX-License-Identifier: MIT
#

# ---- Build stage ----
FROM node:26-alpine@sha256:6bd9ab43c0ec0190ca7b2d193906cb8b7edf6e7f4afa43ddeccd6452710bffb5 AS builder

WORKDIR /app

# This Dockerfile is built from the monorepo root as the context.
COPY TroveWeb/package*.json ./
RUN npm ci --ignore-scripts

COPY TroveWeb ./

# The OpenAPI client is generated from the inlined API spec, which
# openapi-ts.config.ts reads ../TroveAPI/openapi.yaml, which is /TroveAPI from /app.
COPY TroveAPI/openapi.yaml /TroveAPI/openapi.yaml

RUN npm run generate:api && npm run build

# ---- Serve stage ----
# The same minimal base as the server image; the Wolfi Runtime Refresh workflow moves them together.
FROM cgr.dev/chainguard/wolfi-base:latest@sha256:a3d83c66a74e1b56efd55040a69a92e1f7b6d23176636e404379be291b7902f2

# nginx-mainline matches the upstream mainline release. The entrypoint keeps busybox
# for its shell. The account matches the upstream nginx image, and UID/GID 101 owns
# /var/cache/nginx as before. That directory also holds the temporary files, and the
# compiled-in default logs under /var/lib/nginx/logs are links to the container output.
# Refresh the base digest for security fixes: apk upgrade preserves its exact world pins.
RUN apk upgrade --no-cache \
    && apk add --no-cache nginx-mainline \
    && addgroup -S -g 101 nginx \
    && adduser -S -D -H -u 101 -G nginx -g nginx -h /var/cache/nginx -s /sbin/nologin nginx \
    && install -d -o nginx -g nginx -m 0755 /var/cache/nginx \
    && rmdir /var/lib/nginx/tmp \
    && ln -s /var/cache/nginx /var/lib/nginx/tmp \
    && ln -s /dev/stdout /var/lib/nginx/logs/access.log \
    && ln -s /dev/stderr /var/lib/nginx/logs/error.log

ENV APP_ENVIRONMENT=production

COPY --from=builder /app/dist /usr/share/nginx/html
COPY TroveWeb/nginx-main.conf /etc/nginx/nginx.conf
COPY TroveWeb/nginx.conf /etc/nginx/conf.d/default.conf
COPY TroveWeb/nginx-transport /etc/nginx/trove-transport
COPY --chmod=755 TroveWeb/docker-entrypoint.sh /usr/local/bin/trove-web-entrypoint

# Run as non-root for defense in depth
USER nginx

EXPOSE 8080

# nginx finishes open requests before it exits on SIGQUIT.
STOPSIGNAL SIGQUIT

ENTRYPOINT ["/usr/local/bin/trove-web-entrypoint"]
CMD ["nginx", "-g", "daemon off;"]
