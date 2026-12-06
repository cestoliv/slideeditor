# sharp loads a native libvips, so this base image is load-bearing. sharp
# publishes @img/sharp-linuxmusl-x64 and @img/sharp-linuxmusl-arm64, which is
# what makes musl safe here. A dependency whose native module has no musl
# prebuild needs a glibc base instead.
#
# Both stages pin the same digest, so a rebuild of one commit gets one base.
# To take Node or Alpine fixes, bump the digest in both lines. CI caches layers,
# so a rerun reuses the `apk add` layer and its old packages. Only a change at or
# above that layer (the digest, the manifest or the lockfile) refetches them.
FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS build
WORKDIR /app
COPY package.json package-lock.json ./
# --ignore-scripts: prepare runs `npm run build`, but at this point only the
# manifest is in the context, not the source it needs. The explicit `npm run
# build` below (after COPY . .) is what actually builds this stage.
RUN npm ci --ignore-scripts
COPY . .
RUN npm run build

FROM node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a AS runtime
WORKDIR /app
ENV NODE_ENV=production
# package.json defines prepare as `npm run build`, which a production install
# would run without the dev dependencies it needs. --ignore-scripts is what
# stops that, not an optimisation.
#
# The container runs node alone, so npm, npx and corepack go once the install
# is done. Their bundled dependencies would otherwise ship CVEs the app never
# loads.
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts && npm cache clean --force \
  && rm -rf /usr/local/lib/node_modules /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack /root/.npm
# preview_slideshow draws its text through sharp's librsvg, which finds a face
# through fontconfig only. Alpine ships neither fonts nor a fontconfig setup,
# so the bundled faces go where fontconfig looks. A font added from Google
# Fonts lives in the data volume and falls back to a bundled face there.
#
# apk upgrade takes Alpine fixes (busybox, OpenSSL) that the Node image has not
# rebuilt on yet. It shares the cache rule above: a rerun reuses this layer.
RUN apk upgrade --no-cache && apk add --no-cache fontconfig
COPY assets/*.ttf /usr/share/fonts/slide-studio/
RUN fc-cache -f
# export_slideshow draws a ready slideshow in headless Chromium when no editor
# tab has uploaded it (src/server/services/render.ts). playwright-core drives
# this system build, because Playwright ships no browser for musl.
# The emoji font is there because the editor draws emoji in colour, and Alpine
# ships no emoji face for Chromium to fall back on.
# Chromium pulls in ffmpeg. The floor keeps out CVE-2026-135736 (deband filter).
RUN apk add --no-cache chromium font-noto-emoji 'ffmpeg-libavcodec>=8.1.4-r0'
ENV SLIDE_STUDIO_CHROMIUM=/usr/bin/chromium
COPY --from=build /app/dist ./dist
COPY bin ./bin
COPY assets ./assets

# Owned by node so a fresh named volume is writable by the unprivileged user.
RUN mkdir -p /data && chown -R node:node /data
ENV SLIDE_STUDIO_DATA=/data
ENV SLIDE_STUDIO_PORT=4173
# Caddy terminates TLS and forwards over http, so the scheme arrives in a header.
ENV SLIDE_STUDIO_TRUST_PROXY=1
VOLUME ["/data"]
EXPOSE 4173

USER node

# /api/health is deliberately unguarded so this works without a credential.
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:4173/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

# A container that binds loopback is unreachable from the host. That is the same
# bind the server refuses to start on without a password, which is the interlock.
CMD ["node", "bin/slide-studio.mjs", "--host", "0.0.0.0"]
