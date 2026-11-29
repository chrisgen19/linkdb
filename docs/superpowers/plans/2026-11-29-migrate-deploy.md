# linkdb migrate deploy in the build: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace linkdb's start-time `prisma db push` with `prisma migrate deploy` plus a drift check in the Docker build stage, behind a `0_init` baseline matching production.

**Architecture:** A committed `prisma/migrations` baseline; a `build:deploy` npm script (build, migrate, drift check) run by the Dockerfile build stage with `DATABASE_URL` as its only secret ARG; a runtime stage with no Prisma CLI that just runs `node server.js`. Production is baselined with `migrate resolve` before the merge, because auto-deploy is on.

**Tech Stack:** Next.js standalone, Prisma 5.22.0 (no upgrade), Postgres 17, Docker (local: Colima, Docker 29.5.2), Coolify Dockerfile build pack, npm.

**Spec:** `docs/superpowers/specs/2026-11-29-migrate-deploy-design.md`

## Global Constraints

- Prisma stays 5.22.0. No new npm packages.
- Exactly two ARGs in the Dockerfile, both in the build stage: `DATABASE_URL`, then `COOLIFY_BUILD_SECRETS_HASH` immediately before `RUN npm run build:deploy`.
- `build:deploy` order is `next build` -> `prisma migrate deploy` -> drift check; build first so a compile error cannot migrate.
- Drift check: `prisma migrate diff --from-url "$DATABASE_URL" --to-schema-datamodel prisma/schema.prisma --exit-code` (exit 0 = in sync, 2 = drift).
- Runtime `CMD ["node", "server.js"]`, user `node`, no Prisma CLI.
- Never print a real secret value: production checks count names only; production `DATABASE_URL` travels only through a 600-mode env file that is deleted after use.
- No em or en dashes in anything written. No `2>&1` / `2>/dev/null` in commands. Builds and installs are not piped.
- Commits: Conventional Commits, on `feature/migrate-deploy`. Production steps (Task 4) each need the user's go-ahead at the time.

## Review Focus

1. `schema.prisma` edited with no migration: the build must fail at the drift check, not deploy an app that crashes on a missing column. (Task 2, Step 4)
2. Build with no `DATABASE_URL` (variable renamed or unticked in Coolify): the build must fail loudly, not skip migrations. (Task 2, Step 5)
3. Standalone output missing the Prisma query engine once the CLI copies are gone: a database-backed request must still work. (Task 2, Step 6)
4. The `DATABASE_URL` value reaching the shipped image's history or `Config.Env`. (Task 2, Step 7)
5. An old-container restart between `migrate resolve` and the merge: `db push` must not drop `_prisma_migrations`. (Task 4, Step 3)

---

### Task 1: Baseline migration

**Files:**
- Create: `prisma/migrations/migration_lock.toml`
- Create: `prisma/migrations/0_init/migration.sql`

**Interfaces:**
- Produces: `prisma/migrations/0_init` (the migration name Task 4 resolves), `migration_lock.toml` with `provider = "postgresql"`.

- [ ] **Step 1: Install dependencies locally**

Run: `npm ci`
Expected: exit 0, `prisma generate` runs in postinstall.

- [ ] **Step 2: Generate the baseline**

Run: `npx prisma migrate diff --from-empty --to-schema-datamodel prisma/schema.prisma --script > prisma/migrations/0_init/migration.sql` (create the directory first). Write `migration_lock.toml` in Prisma's standard format with `provider = "postgresql"`.
Expected: SQL with `CREATE TABLE` for `User`, `Link`, `Actress`, `_ActressToLink`, plus indexes and foreign keys.

- [ ] **Step 3: Prove it matches production (read-only)**

On the VPS, inside the running linkdb container (`docker ps --filter name=f4s4gco4o084kggsswo444kc`), run `node node_modules/prisma/build/index.js migrate diff --from-empty --to-url "$DATABASE_URL" --script` via `sh -c` so the value is expanded in the container and never echoed. Save the output on the Mac and `diff` it against `0_init/migration.sql`.
Expected: no differences. If any, stop and report them.

- [ ] **Step 4: Commit**

`git add prisma/migrations && git commit -m "build(prisma): add 0_init baseline migration"`

---

### Task 2: Migrate and drift-check in the Docker build

**Files:**
- Modify: `package.json` (scripts)
- Modify: `Dockerfile`

**Interfaces:**
- Consumes: `prisma/migrations` from Task 1.
- Produces: npm script `build:deploy`; image whose build needs `--build-arg DATABASE_URL` and whose runtime needs only runtime env (`DATABASE_URL`, `NEXTAUTH_SECRET`, `NEXTAUTH_URL`).

- [ ] **Step 1: package.json**

`build:deploy`: `next build && prisma migrate deploy && prisma migrate diff --from-url \"$DATABASE_URL\" --to-schema-datamodel prisma/schema.prisma --exit-code`. `start`: `next start`. Delete `vercel-build`.

- [ ] **Step 2: Dockerfile**

Header: replace the "No ARG may appear" paragraph with the two-ARG rule from the spec (Design > Dockerfile), plus: injection OFF, `include_network_hosts_in_build` ON, no separate build server. Build stage: `ARG DATABASE_URL` before `COPY . .`, `ARG COOLIFY_BUILD_SECRETS_HASH` right before `RUN npm run build:deploy` (replacing `RUN npm run build`). Runtime: delete the three Prisma `COPY` lines and their comment; `CMD ["node", "server.js"]`. Update the runtime-stage comment that mentions "the Prisma CLI for the start-time db push".

- [ ] **Step 3: Fresh-database build passes**

Start a throwaway local Postgres inside the Colima VM: `docker run -d --name linkdb-plan-pg --network host -e POSTGRES_PASSWORD=plantest -e PGPORT=55432 postgres:17-alpine`. Test URL: `postgresql://postgres:plantest@127.0.0.1:55432/postgres`.
Run: `docker build --network host --build-arg DATABASE_URL=<test URL> --build-arg COOLIFY_BUILD_SECRETS_HASH=t1 -t linkdb:migrate-test .`
Expected: exit 0; log shows `0_init` applied and the drift check exits 0. A second build with `COOLIFY_BUILD_SECRETS_HASH=t2` shows "No pending migrations to apply" and exits 0.

- [ ] **Step 4: Forgotten migration fails the build** (Review Focus 1)

Temporarily add `driftProbe String?` to `model Link` in `schema.prisma` (no migration), rebuild with `COOLIFY_BUILD_SECRETS_HASH=t3`.
Expected: build FAILS at the drift check (exit code 2 from `migrate diff`), the log shows `ALTER TABLE "Link" ADD COLUMN "driftProbe"`. Revert the schema with `git checkout prisma/schema.prisma`.

- [ ] **Step 5: Missing DATABASE_URL fails the build** (Review Focus 2)

Rebuild with no `--build-arg DATABASE_URL`.
Expected: build FAILS at `prisma migrate deploy` with Prisma's missing environment variable error.

- [ ] **Step 6: Runtime serves a database-backed request** (Review Focus 3)

`docker run -d --name linkdb-plan-app --network host -e PORT=3300 -e DATABASE_URL=<test URL> -e NEXTAUTH_SECRET=plantest -e NEXTAUTH_URL=http://localhost:3300 linkdb:migrate-test`, then via `docker exec linkdb-plan-app curl -s -o /dev/null -w '%{http_code}'`:
- `GET http://localhost:3300/api/health` -> `200`
- `POST http://localhost:3300/api/register` with JSON `{"email":"plan@example.test","password":"plantest123","name":"Plan"}` -> `201`
- the same POST again -> `409`

If the POST returns 500 with a Prisma engine or client-not-found error in `docker logs`, add back only `COPY --from=build /app/node_modules/.prisma ./node_modules/.prisma` and `COPY --from=build /app/node_modules/@prisma/client ./node_modules/@prisma/client`, rebuild, and rerun this step. Record which copies were needed in the commit body.

- [ ] **Step 7: No secret in the image** (Review Focus 4)

Count only: `docker history --no-trunc --format '{{.CreatedBy}}' linkdb:migrate-test | grep -c 'plantest'` and `| grep -c 'DATABASE_URL='`; `docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' linkdb:migrate-test | grep -c DATABASE_URL`; `docker image inspect --format '{{.Config.User}} {{json .Config.Cmd}}'`.
Expected: `0`, `0`, `0`, `node ["node","server.js"]`. Note the image size versus the current 1.02GB.

- [ ] **Step 8: Clean up and commit**

`docker rm -f linkdb-plan-app linkdb-plan-pg && docker rmi linkdb:migrate-test`. Run `npm run lint` and `npx tsc --noEmit` (both exit 0).
`git add package.json Dockerfile && git commit -m "build(docker): run prisma migrate deploy and a drift check in the build stage"`

---

### Task 3: README for Coolify and migrations

**Files:**
- Modify: `README.md` (lines near 90, 275-310, 331)

- [ ] **Step 1: Rewrite**

Replace "Deployment (Vercel)" and "Vercel Logs" with a Coolify section: Dockerfile build pack; only `DATABASE_URL` is build-time, others runtime-only; "Inject Build Args to Dockerfile" off; migrations and the drift check run in the build, so a failed migration fails the deploy and the old container keeps serving. Replace `npx prisma db push` with `npx prisma migrate dev --name <change>` (note: needs permission to create a shadow database). Leave the line-29 "Vercel logs" feature bullet reworded to not mention Vercel.

- [ ] **Step 2: Verify and commit**

`grep -n -iE "vercel|db push" README.md` -> no matches.
`git add README.md && git commit -m "docs(readme): document the Coolify deploy and the migrate dev workflow"`

---

### Task 4: Production rollout (each step needs the user's go-ahead)

**Files:** none in the repo.

**Interfaces:**
- Consumes: `prisma/migrations` (Task 1), the pushed branch and PR.

- [ ] **Step 1: Push and open the PR** (ask first). Merge commit later, never squash.

- [ ] **Step 2: Mark 0_init applied in production** (ask first)

On the VPS: copy `prisma/migrations` to `/root/linkdb-migrations`. With `c` = the linkdb container and `img` = its image, `umask 077` and write `DATABASE_URL=<value from docker exec $c printenv DATABASE_URL>` to `/root/linkdb.env` without echoing it. Run `docker run --rm --network coolify --env-file /root/linkdb.env -v /root/linkdb-migrations:/app/prisma/migrations:ro --entrypoint node $img node_modules/prisma/build/index.js migrate resolve --applied 0_init`. Then `rm /root/linkdb.env` and the copied migrations.
Expected: "Migration 0_init marked as applied."

- [ ] **Step 3: Old container restart is harmless** (Review Focus 5)

In the running container: `migrate diff --from-url "$DATABASE_URL" --to-schema-datamodel prisma/schema.prisma --script`.
Expected: "This is an empty migration." If it would drop `_prisma_migrations`, stop and tell the user before any restart or merge.

- [ ] **Step 4: Merge** (ask first) with a merge commit; auto-deploy starts.

- [ ] **Step 5: Verify production**

Deploy `finished`; container healthy, 0 restarts; `https://linkdb.cgdiomampo.dev` 200; `_prisma_migrations` has exactly one row, `0_init`, finished; image history and `Config.Env` contain 0 of the app's secret names (count names only); image `Config.Cmd` is `["node","server.js"]`; image size noted. Then delete the branch's local worktree or branch only when the user asks.
