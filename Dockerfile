# Multi-stage standalone build for Coolify (Build Pack: Dockerfile).
#
# Why not the Playwright image: it ships full Chromium, Firefox, WebKit and ffmpeg (about
# 1.2GB). linkdb only launches Chromium with `headless: true`, which Playwright runs on the
# separate chromium-headless-shell build, so the runtime installs that alone.
#
# Every stage is Debian bookworm, so the Prisma query engine generated in the build (target
# debian-openssl-3.0.x) and Chromium's system libraries both match the runtime.
#
# No ARG may appear in this file. Coolify passes `--build-arg KEY` for every build-time
# variable (DATABASE_URL and NEXTAUTH_SECRET included), and an ARG with a matching name
# records the real value in the image history. "Inject Build Args to Dockerfile" must stay
# OFF for the same reason.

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
# NEXT_OUTPUT switches next.config.ts to standalone output for this build only.
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    NEXT_OUTPUT=standalone
COPY . .
RUN npm run build

# Runtime: the standalone server, the Chromium headless shell, and the Prisma CLI for the
# start-time `db push`. No dev dependencies, no build cache.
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

# `prisma db push` runs at every start (as `npm start` did before) and the standalone
# trace does not include the CLI, so it is copied in with its engines.
COPY --from=deps /app/node_modules/prisma ./node_modules/prisma
COPY --from=deps /app/node_modules/@prisma ./node_modules/@prisma
COPY --from=build /app/prisma ./prisma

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
CMD ["sh", "-c", "node node_modules/prisma/build/index.js db push --skip-generate && exec node server.js"]
