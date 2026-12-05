ARG NODE_IMAGE_VERSION="22-alpine"
# Must track the major that wrote pnpm-lock.yaml (lockfileVersion 9.0), which is also
# the major Vercel picks for this repo. pnpm 11+ fails this build: it makes ignored
# dependency build scripts fatal (ERR_PNPM_IGNORED_BUILDS) and re-runs an install
# before every `pnpm run`, which cannot work against the root-owned store in the
# runner stage.
ARG PNPM_VERSION="10"

# Install dependencies only when needed
FROM node:${NODE_IMAGE_VERSION} AS deps
# Check https://github.com/nodejs/docker-node/tree/b4117f9333da4138b03a546ec926ef50a31506c3#nodealpine to understand why libc6-compat might be needed.
RUN apk add --no-cache libc6-compat
WORKDIR /app
ARG PNPM_VERSION
COPY package.json pnpm-lock.yaml ./
RUN npm install -g pnpm@${PNPM_VERSION}
RUN pnpm install --frozen-lockfile

# Rebuild the source code only when needed
FROM node:${NODE_IMAGE_VERSION} AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
COPY docker/proxy.ts ./src

ARG BASE_PATH

ENV BASE_PATH=$BASE_PATH
ENV NEXT_TELEMETRY_DISABLED=1
ENV DATABASE_URL="postgresql://user:pass@localhost:5432/dummy"

RUN npm run build-docker

# Production image, copy all the files and run next
FROM node:${NODE_IMAGE_VERSION} AS runner
WORKDIR /app

ARG PNPM_VERSION
ARG PRISMA_VERSION="7.3.0"
ARG NODE_OPTIONS

ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
ENV NODE_OPTIONS=$NODE_OPTIONS

RUN addgroup --system --gid 1001 nodejs
RUN adduser --system --uid 1001 nextjs
RUN set -x \
    && apk add --no-cache curl \
    && npm install -g pnpm@${PNPM_VERSION}

COPY --from=builder --chown=nextjs:nodejs /app/public ./public
COPY --from=builder /app/prisma ./prisma
COPY --from=builder /app/prisma.config.ts ./prisma.config.ts
COPY --from=builder /app/scripts ./scripts
COPY --from=builder /app/generated ./generated

# Automatically leverage output traces to reduce image size
# https://nextjs.org/docs/advanced-features/output-file-tracing
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static

# Script dependencies for start-docker (check-db.js, and the `prisma migrate deploy` it
# shells out to, which needs node_modules/.bin on PATH).
#
# Installed into a scratch prefix and merged in afterwards, because the standalone copy
# above ships its own trace-pruned node_modules. Installing before that copy lets it
# replace these packages with stubs: node_modules/semver ends up pointing at
# .pnpm/semver@7.7.4/node_modules/semver, which holds a package.json and no index.js, and
# `pnpm start-docker` dies in check-db.js with ERR_MODULE_NOT_FOUND on semver.
RUN mkdir -p /opt/script-deps && cd /opt/script-deps \
    && echo '{"name":"umami-script-deps","private":true}' > package.json \
    && pnpm --allow-build='@prisma/engines' add npm-run-all dotenv chalk semver \
        prisma@${PRISMA_VERSION} \
        @prisma/client@${PRISMA_VERSION} \
        @prisma/adapter-pg@${PRISMA_VERSION} \
    && mkdir -p /app/node_modules \
    && cp -af /opt/script-deps/node_modules/. /app/node_modules/ \
    && rm -rf /opt/script-deps \
    && chown -R nextjs:nodejs /app/node_modules

USER nextjs

EXPOSE 3000

ENV HOSTNAME=0.0.0.0
ENV PORT=3000

CMD ["pnpm", "start-docker"]