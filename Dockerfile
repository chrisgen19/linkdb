# Multi-stage standalone build for Coolify (Build Pack: Dockerfile).
#
# Why not the Playwright image: it ships full Chromium, Firefox, WebKit and ffmpeg (about
# 1.2GB). linkdb only launches Chromium with `headless: true`, which Playwright runs on the
# separate chromium-headless-shell build, so the runtime installs that alone.
#
# Every stage is Debian bookworm, so the Prisma query engine generated in the build (target
# debian-openssl-3.0.x) and Chromium's system libraries both match the runtime.
#
# THE ARG RULE. Exactly two ARGs may appear in this file, both in the build stage:
#
#   DATABASE_URL                 `prisma migrate deploy` runs in the build and needs the database
#   COOLIFY_BUILD_SECRETS_HASH   Coolify's hash of all build-time variables, keyed with its
#                                APP_KEY, so not itself a secret
#
# Coolify passes `--build-arg KEY` for every build-time variable, and an ARG with a matching
# name records the real value in that stage's history. The runtime stage never inherits from
# the build stage, so DATABASE_URL does not reach the shipped image. A third ARG is a leak,
# whatever it is named. "Inject Build Args to Dockerfile" must stay OFF: it inserts an ARG for
# every build-time variable after every FROM, which defeats this rule.
#
# Migrations run in the build, not at container start. A failed migration or drift check
# fails `docker build`, Coolify marks the deploy failed, and the previous container keeps
# serving. Restarts never touch the schema. The build reaches the database only because
# Coolify builds with `--network host` plus `--add-host` entries for its network's
# containers: `include_network_hosts_in_build` must stay ON, and the app must not move to a
# separate build server.

FROM node:24-bookworm-slim AS deps
WORKDIR /app
RUN apt-get update \
  && apt-get install -y --no-install-recommends openssl ca-certificates \
  && rm -rf /var/lib/apt/lists/*
# Only the files that decide dependencies, so this layer survives source changes.
# postinstall runs `prisma generate`, which needs the schema.
COPY package.json package-lock.json ./
COPY prisma ./prisma
# Browsers are installed in the runtime stage only, never in the build stages.
ENV PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
RUN npm ci --include=dev

FROM deps AS build
ARG DATABASE_URL
# NEXT_OUTPUT switches next.config.ts to standalone output for this build only.
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    NEXT_OUTPUT=standalone
COPY . .
# Part of the cache key of the RUN below, so changing any Coolify variable and redeploying
# re-runs the migrations instead of reusing the layer.
ARG COOLIFY_BUILD_SECRETS_HASH
# next build, then prisma migrate deploy, then a drift check that fails the build when
# schema.prisma has a change with no migration. Building first means a compile error
# cannot migrate the database.
RUN npm run build:deploy

# Runtime: the standalone server and the Chromium headless shell. No Prisma CLI, no
# migrations, no dev dependencies, no build cache.
FROM node:24-bookworm-slim AS runtime
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    HOSTNAME=0.0.0.0 \
    PORT=3000 \
    PLAYWRIGHT_BROWSERS_PATH=/ms-playwright
WORKDIR /app

# curl and wget: Coolify injects its HTTP health check as `curl ... || wget ...`, and adds
# those packages itself only for Nixpacks builds. node:24-bookworm-slim has neither.
# openssl: Prisma detects the OpenSSL version to pick its engine.
RUN apt-get update \
  && apt-get install -y --no-install-recommends openssl ca-certificates curl wget \
  && rm -rf /var/lib/apt/lists/*

# The headless shell and its OS libraries, at the exact Playwright version in the lockfile.
COPY --from=deps /app/node_modules/playwright-core ./node_modules/playwright-core
RUN node node_modules/playwright-core/cli.js install --with-deps --only-shell chromium \
  && rm -rf /var/lib/apt/lists/*

COPY --from=build /app/.next/standalone ./
COPY --from=build /app/.next/static ./.next/static

# Run as the unprivileged `node` user (uid 1000) that node:24-bookworm-slim ships, so a
# page that exploits Chromium does not get root in the container. Everything above stays
# root-owned and read-only to it: /ms-playwright and /app are world-readable, and the
# browser binaries are 755. The one runtime write is the next/image optimizer cache, so
# only .next/cache belongs to `node`.
#
# Chromium still runs with --no-sandbox, which Playwright passes by default
# (chromiumSandbox: false) as well as lib/fetch-page.ts. Tested on the Coolify host: with
# chromiumSandbox: true it fails to start ("Chromium sandboxing failed!"), because the
# container's default seccomp/AppArmor confinement and the host's
# kernel.apparmor_restrict_unprivileged_userns=1 leave it no user namespaces. Enabling the
# sandbox therefore needs container or host changes, not just a flag.
RUN mkdir -p .next/cache && chown node:node .next/cache
USER node

EXPOSE 3000
CMD ["node", "server.js"]
