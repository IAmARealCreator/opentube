# Single-image deployment for OpenTube.
#
# docker-compose.yml remains the multi-service setup (Postgres, Valkey, backend,
# worker, nginx, Caddy). This image collapses it into one container so the app
# can run on a single-port web host: the Fastify backend serves the built SPA,
# the API and /media, and deploy/entrypoint.sh starts the embedded PostgreSQL,
# Redis, database migrations and the FFmpeg worker.
FROM node:22-alpine AS build
RUN apk upgrade --no-cache && apk add --no-cache openssl python3 make g++
WORKDIR /app
COPY package.json package-lock.json tsconfig.base.json ./
COPY packages/shared/package.json packages/shared/package.json
COPY apps/backend/package.json apps/backend/package.json
COPY apps/worker/package.json apps/worker/package.json
COPY apps/frontend/package.json apps/frontend/package.json
RUN npm ci
COPY packages/shared packages/shared
COPY apps/backend apps/backend
COPY apps/worker apps/worker
COPY apps/frontend apps/frontend
RUN npm run build

FROM node:22-alpine AS runtime
# The date keys the build cache so this layer installs today's OS fixes; AppJet keeps it current on deploy.
RUN echo "os-refresh 2026-12-07" && apk upgrade --no-cache && \
    apk add --no-cache ffmpeg openssl redis wget && \
    (apk add --no-cache postgresql postgresql-client || \
     apk add --no-cache postgresql17 postgresql17-client || \
     apk add --no-cache postgresql16 postgresql16-client)
WORKDIR /app
COPY --from=build /app ./
COPY deploy/entrypoint.sh /app/deploy/entrypoint.sh
RUN chmod +x /app/deploy/entrypoint.sh && \
    addgroup -g 10001 appjet && \
    adduser -u 10001 -G appjet -D -s /bin/sh -h /home/appjet appjet && \
    mkdir -p /app/data /app/data/storage /home/appjet && \
    chown -R 10001:10001 /app/data /home/appjet /app/deploy
ENV NODE_ENV=production
ENV PORT=3000
ENV HOME=/home/appjet
EXPOSE 3000
USER appjet
CMD ["sh", "/app/deploy/entrypoint.sh"]
