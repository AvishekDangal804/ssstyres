# syntax=docker/dockerfile:1

# SSS Wheels & Tyres website -- production image for the VPS.
#
# Built by .github/workflows/deploy-vps.yml on GitHub's runners and pushed to
# GHCR; the VPS only pulls and runs it. Uses Next's `output: "standalone"`
# (next.config.ts), so the final image holds server.js plus the traced
# node_modules, not the whole dependency tree.
#
# Local test:
#   docker build -t ssstyres-web .
#   docker run --rm -p 3000:3000 ssstyres-web   -> http://localhost:3000

ARG NODE_VERSION=22-alpine

# ---- 1. Dependencies --------------------------------------------------------
FROM node:${NODE_VERSION} AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund

# ---- 2. Build ---------------------------------------------------------------
FROM node:${NODE_VERSION} AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .

# Public base URL for sitemap/robots/OG tags (see src/lib/site.ts). Baked in at
# build time because those routes are prerendered. Empty = the code's default.
ARG SITE_URL=""
ENV SITE_URL=${SITE_URL}
ENV NEXT_TELEMETRY_DISABLED=1

RUN npm run build

# ---- 3. Runtime -------------------------------------------------------------
FROM node:${NODE_VERSION} AS runner
WORKDIR /app

ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    PORT=3000 \
    HOSTNAME=0.0.0.0

# Run as an unprivileged user. It owns /app/.next so the image optimizer can
# write its cache (.next/cache/images).
RUN addgroup -S -g 1001 nodejs && adduser -S -u 1001 -G nodejs nextjs

COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static
COPY --from=builder --chown=nextjs:nodejs /app/public ./public

# Created here (owned by nextjs) so the compose file's named volume mounted on
# it starts with the right owner -- Docker seeds a new volume from the image.
RUN mkdir -p .next/cache && chown nextjs:nodejs .next/cache

USER nextjs
EXPOSE 3000

# robots.txt is a cheap prerendered route -- a 200 means the server is up.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD wget -q --spider http://127.0.0.1:3000/robots.txt || exit 1

CMD ["node", "server.js"]
