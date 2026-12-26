# lightngx ships in two flavours from this one Dockerfile:
#
#   --target light  ->  nginx (official Debian image) + the single static Go
#                       binary that serves the management UI and supervises
#                       the nginx master. Nothing else — the lean image.
#                       (Always pass a --target: with none, Docker builds the
#                       last stage, which is full.)
#
#   --target full   ->  light PLUS the CrowdSec lua bouncer, nginx-module-vts,
#                       lua-resty-openidc and lua-resty-acme. CrowdSec turns on from
#                       CROWDSEC_LAPI_KEY; the VTS module is loaded by default
#                       (inert until you add a zone). On the light image the
#                       CrowdSec env safely no-ops with a warning.
#
# The full-only modules can never come from Debian's libnginx-mod-* —
# nginx's dynamic-module ABI check is EXACT and --with-compat does not relax
# it — so NDK + lua-nginx-module + LuaJIT + VTS are built from source against
# the EXACT nginx the base ships (detected from `nginx -v`), and a build-time
# nginx startup loads all three modules and resolves the Lua deps: upstream
# breakage fails the BUILD, never ships silently. Pin one-offs with *_REF.

ARG NGINX_IMAGE=nginx:mainline-trixie

# CrowdSec 1.8.3 ships binaries built with Go 1.27.4. Rebuild the binaries
# with the patched toolchain and keep the upstream image's staged config.
ARG CROWDSEC_IMAGE=crowdsecurity/crowdsec:v1.8.3
FROM golang:1.27.5-alpine3.24 AS crowdsec-build
ENV GOTOOLCHAIN=local
RUN apk upgrade --no-cache \
    && apk add --no-cache build-base binutils-gold pkgconf
ADD --checksum=sha256:7a9a4824958586980926a300b4717202485c4b4115ac031822e29aa4ef207e48 \
    https://github.com/google/re2/archive/refs/tags/2023-03-01.tar.gz /tmp/re2.tgz
RUN tar -xzf /tmp/re2.tgz -C /tmp && make -C /tmp/re2-2023-03-01 -j"$(nproc)" install
ADD --checksum=sha256:170f2d3e126c17a1eb357bd72443d8d8dd1f1969d0aabbf791b0f92b3d932187 \
    https://github.com/crowdsecurity/crowdsec/archive/refs/tags/v1.8.3.tar.gz /tmp/crowdsec.tgz
WORKDIR /src/crowdsec
RUN set -eux; \
    tar -xzf /tmp/crowdsec.tgz --strip-components=1; \
    go get golang.org/x/net@v0.64.0 github.com/klauspost/compress@v1.20.2 \
        go.opentelemetry.io/otel@v1.47.0 go.opentelemetry.io/otel/sdk@v1.47.0 \
        github.com/mattn/go-sqlite3@v1.14.55; \
    go mod tidy; \
    make build DOCKER_BUILD=1 BUILD_STATIC=1 BUILD_VERSION=v1.8.3 BUILD_TAG=8a7a1774 \
        CGO_CFLAGS=-D_LARGEFILE64_SOURCE; \
    go install github.com/mikefarah/yq/v4@v4.55.1; \
    mkdir -p /out/plugins; \
    cp cmd/crowdsec/crowdsec cmd/crowdsec-cli/cscli /go/bin/yq /out/; \
    for plugin in cmd/notification-*; do cp "$plugin/${plugin##*/}" /out/plugins/; done

FROM ${CROWDSEC_IMAGE} AS crowdsec
RUN apk upgrade --no-cache
COPY --from=crowdsec-build /out/crowdsec /out/cscli /out/yq /usr/local/bin/
COPY --from=crowdsec-build /out/plugins/ /usr/local/lib/crowdsec/plugins/
RUN cscli version

#############################################################
# Stage 1: frontend
#############################################################
FROM node:22.24.0-trixie-slim AS web
RUN apt-get update \
    && apt-get upgrade -y --with-new-pkgs \
    && rm -rf /var/lib/apt/lists/*
RUN npm install --global npm@11.21.3
WORKDIR /src/web/app
COPY web/app/package.json web/app/package-lock.json ./
RUN npm ci
COPY web/app/ ./
RUN npm run build

#############################################################
# Stage 2: backend (frontend embedded)
#############################################################
FROM golang:1.27.5-trixie AS build
RUN apt-get update \
    && apt-get upgrade -y --with-new-pkgs \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
COPY --from=web /src/web/dist ./web/dist
ARG VERSION=dev
RUN CGO_ENABLED=0 go build -trimpath \
        -ldflags "-s -w -X main.version=${VERSION}" \
        -o /out/lightngx ./cmd/lightngx

#############################################################
# Stage 3 (assets): CrowdSec bouncer + pure-lua deps        [full only]
#############################################################
FROM debian:trixie-slim AS assets

# Packagecloud still serves 1.2.2. The newer release streams AppSec request
# bodies from disk instead of loading the entire upload into worker memory.
ARG CS_NGINX_BOUNCER_VERSION=1.2.6
ARG CS_NGINX_BOUNCER_SHA256=17ea1e5a4805dd292263dd62a07409a9dfcbd4e9a4b62beca2c15abcda7227ae

RUN set -eux; \
    apt-get update; \
    apt-get upgrade -y --with-new-pkgs; \
    apt-get install -y --no-install-recommends curl ca-certificates luarocks; \
    \
    bouncer_tag="v${CS_NGINX_BOUNCER_VERSION}"; \
    curl -fsSL "https://github.com/crowdsecurity/cs-nginx-bouncer/releases/download/${bouncer_tag}/crowdsec-nginx-bouncer.tgz" \
        -o /tmp/bouncer.tgz; \
    printf '%s  %s\n' "$CS_NGINX_BOUNCER_SHA256" /tmp/bouncer.tgz | sha256sum -c -; \
    tar -xzf /tmp/bouncer.tgz -C /tmp; \
    bouncer="/tmp/crowdsec-nginx-bouncer-${bouncer_tag}"; \
    mkdir -p /assets/bouncer/lua /assets/bouncer/templates; \
    cp -r "$bouncer/lua-mod/lib/crowdsec.lua" "$bouncer/lua-mod/lib/plugins" /assets/bouncer/lua/; \
    cp "$bouncer/lua-mod/templates/ban.html" "$bouncer/lua-mod/templates/captcha.html" /assets/bouncer/templates/; \
    cp "$bouncer/nginx/crowdsec_nginx.conf" /assets/bouncer/; \
    cp "$bouncer/lua-mod/config_example.conf" /assets/bouncer/crowdsec-nginx-bouncer.conf; \
    \
    # lua-resty-http / -string: tiny pure-lua bouncer deps not in Debian.
    luarocks install lua-resty-http   --tree=/assets/luatree; \
    luarocks install lua-resty-string --tree=/assets/luatree; \
    # lua-resty-openidc (+ its pure-lua dep tree: -session, -jwt, -jit-uuid,
    # -hmac, -rsa — all LuaJIT FFI over the base OpenSSL, nothing in
    # lib/lua/5.1). The build guard requires resty.openidc.
    luarocks install lua-resty-openidc --tree=/assets/luatree; \
    # 1.9.5 fixes login return-URL validation and concurrent logout revocation.
    OIDC_VER="$(luarocks show --tree=/assets/luatree --mversion lua-resty-openidc)"; \
    dpkg --compare-versions "$OIDC_VER" ge 1.9.5-1 \
        || { echo "FATAL: lua-resty-openidc $OIDC_VER lacks security fixes (need 1.9.5-1+)" >&2; exit 1; }; \
    # pure-lua => no lib/lua/5.1; pre-create so the final COPY is a no-op.
    mkdir -p /assets/luatree/lib/lua/5.1

# Pin the ACME client and lock implementation without replacing the shared
# OpenSSL, HTTP and string libraries already installed for OIDC and CrowdSec.
ADD --checksum=sha256:fdebe5e6f9c1bb605ccc33e26707c0609dc57664bb830959b645d7386fa146c6 \
    https://codeload.github.com/fffonion/lua-resty-acme/tar.gz/d3482b39231c9bc15a5cbc093ed920438f627a5d /tmp/acme.tgz
ADD --checksum=sha256:b4ddcd47db347e9adf5c1e1491a6279a6ae2a3aff3155ef77ea0a65c998a69c1 \
    https://codeload.github.com/openresty/lua-resty-lock/tar.gz/refs/tags/v0.09 /tmp/lock.tgz
RUN set -eux; \
    for lib in acme lock; do \
        tar -xzf "/tmp/$lib.tgz" -C /assets/luatree/share/lua/5.1 \
            --strip-components=2 --wildcards '*/lib/resty/*'; \
    done

# Apply Debian updates once so the module builder and runtime use the same
# patched NGINX and shared libraries.
FROM ${NGINX_IMAGE} AS nginx-base

RUN set -eux; \
    grep -qiE '^ID(_LIKE)?=.*debian' /etc/os-release; \
    apt-get update; \
    apt-get upgrade -y --with-new-pkgs; \
    rm -rf /var/lib/apt/lists/*

# The December 2026 NGINX security fixes require mainline 1.31.11+
# or stable 1.30.9+.
RUN set -eux; \
    NGX_VER="$(nginx -v 2>&1 | sed -n 's|^nginx version: nginx/||p')"; \
    if ! dpkg --compare-versions "$NGX_VER" ge 1.31.11 \
        && ! { dpkg --compare-versions "$NGX_VER" ge 1.30.9 \
               && dpkg --compare-versions "$NGX_VER" lt 1.31.0; }; then \
        echo "FATAL: nginx $NGX_VER lacks security fixes (need 1.31.11+ or 1.30.9+)" >&2; \
        exit 1; \
    fi; \
    nginx -v

#############################################################
# Stage 4 (builder): compile LuaJIT + NDK + lua + VTS       [full only]
#                    against the EXACT nginx the base ships
#############################################################
FROM nginx-base AS builder

# Unpinned by default: track each project's default branch (upstream
# fixes nginx-compat there first; the lua set moves in lockstep). The
# final `nginx -t` guard fails the build on an incompatible combo.
ARG VTS_REF=
ARG NDK_REF=
ARG LUA_NGINX_MODULE_REF=
ARG LUA_RESTY_CORE_REF=
ARG LUA_RESTY_LRUCACHE_REF=
ARG LUAJIT2_REF=

# VTS dashboard baked into the module. By default this is our Lightngx-styled
# dashboard (docker/vts-dashboard.html, tracked). Override it by dropping your
# own status.html into docker/vts/ before building, or set
# VTS_STOCK_DASHBOARD=1 to fall back to nginx-module-vts's stock page.
ARG VTS_STOCK_DASHBOARD=
COPY docker/vts-dashboard.html /tmp/vts-default.html
COPY docker/vts/               /tmp/vts-custom/

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates curl git build-essential perl libpcre2-dev libssl-dev zlib1g-dev; \
    NGX_VER="$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"; \
    clone() { \
        if [ -n "$3" ]; then git clone --depth 1 --branch "$3" "$2" "$1"; \
        else git clone --depth 1 "$2" "$1"; fi; \
    }; \
    cd /tmp; \
    curl -fsSL "https://nginx.org/download/nginx-${NGX_VER}.tar.gz" | tar xz; \
    \
    # LuaJIT (OpenResty fork) — lua-nginx-module's runtime, installed to
    # the exact /usr/local prefix the module links against.
    clone /tmp/luajit2 https://github.com/openresty/luajit2.git "${LUAJIT2_REF}"; \
    make -C /tmp/luajit2 -j"$(nproc)"; \
    make -C /tmp/luajit2 install PREFIX=/usr/local; \
    ldconfig; \
    export LUAJIT_LIB=/usr/local/lib; \
    export LUAJIT_INC=/usr/local/include/luajit-2.1; \
    \
    clone /tmp/ndk              https://github.com/vision5/ngx_devel_kit.git      "${NDK_REF}"; \
    clone /tmp/lua-nginx-module https://github.com/openresty/lua-nginx-module.git "${LUA_NGINX_MODULE_REF}"; \
    clone /tmp/vts              https://github.com/vozlt/nginx-module-vts.git     "${VTS_REF}"; \
    echo "compiling against nginx ${NGX_VER}:" \
         "luajit2($(git -C /tmp/luajit2 rev-parse --short HEAD))" \
         "ndk($(git -C /tmp/ndk rev-parse --short HEAD))" \
         "lua-nginx-module($(git -C /tmp/lua-nginx-module rev-parse --short HEAD))" \
         "vts($(git -C /tmp/vts rev-parse --short HEAD))"; \
    \
    # Pick the dashboard to compile in: an override in docker/vts/ wins,
    # else our tracked default, else (VTS_STOCK_DASHBOARD=1) the stock page.
    # tplToDefine.sh must run from util/ (it calls `perl fileToHex.pl` by
    # bare name) and exits 0 even on failure, so assert the macro has a body.
    DASH=/tmp/vts-default.html; \
    [ -f /tmp/vts-custom/status.html ] && DASH=/tmp/vts-custom/status.html; \
    [ -n "${VTS_STOCK_DASHBOARD}" ] && DASH=; \
    if [ -n "$DASH" ]; then \
        chmod +x /tmp/vts/util/tplToDefine.sh; \
        ( cd /tmp/vts/util && ./tplToDefine.sh "$DASH" ) \
            > /tmp/vts/src/ngx_http_vhost_traffic_status_module_html.h; \
        grep -qF '\x' /tmp/vts/src/ngx_http_vhost_traffic_status_module_html.h \
            || { echo "FATAL: VTS dashboard header is empty (tplToDefine.sh failed)" >&2; exit 1; }; \
        echo "baked VTS dashboard from $DASH"; \
    fi; \
    \
    # NDK must precede lua-nginx-module. --with-http_ssl_module is
    # REQUIRED: lua-nginx-module gates lua_ssl_* + TLS cosockets behind
    # NGX_HTTP_SSL at COMPILE time and --with-compat does not define it —
    # without it nginx rejects the CrowdSec snippet at runtime.
    cd "nginx-${NGX_VER}"; \
    ./configure --with-compat --with-http_ssl_module \
        --add-dynamic-module=/tmp/ndk \
        --add-dynamic-module=/tmp/lua-nginx-module \
        --add-dynamic-module=/tmp/vts; \
    make -j"$(nproc)" modules; \
    \
    mkdir -p /assets/modules /assets/luajit/share /assets/luaresty; \
    cp objs/ndk_http_module.so \
       objs/ngx_http_lua_module.so \
       objs/ngx_http_vhost_traffic_status_module.so /assets/modules/; \
    cp -a /usr/local/lib/libluajit-5.1.so* /assets/luajit/; \
    cp -a /usr/local/share/luajit-2.1/.    /assets/luajit/share/; \
    \
    # lua-resty-core / -lrucache: MANDATORY for modern lua-nginx-module
    # (init_by_lua loads resty.core or aborts). Same upstream branch as
    # the module => guaranteed-compatible pair.
    clone /tmp/lua-resty-core     https://github.com/openresty/lua-resty-core.git     "${LUA_RESTY_CORE_REF}"; \
    clone /tmp/lua-resty-lrucache https://github.com/openresty/lua-resty-lrucache.git "${LUA_RESTY_LRUCACHE_REF}"; \
    cp -a /tmp/lua-resty-core/lib/.     /assets/luaresty/; \
    cp -a /tmp/lua-resty-lrucache/lib/. /assets/luaresty/

#############################################################
# Target: light — nginx + the lightngx binary, nothing else
#############################################################
FROM nginx-base AS light

# Runtime deps: ca-certificates (OIDC login to the UI's IdP over TLS) and
# logrotate (the supervisor runs it on a timer — no cron in the image).
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates logrotate; \
    rm -rf /var/lib/apt/lists/*

# Example UI reverse-proxy vhosts to copy into conf.d.
COPY docker/ui-proxy.conf     /usr/share/lightngx/examples/ui-proxy.conf
COPY docker/ui-proxy-tls.conf /usr/share/lightngx/examples/ui-proxy-tls.conf
COPY docker/logrotate-nginx.conf /etc/logrotate.d/nginx

# Debian-convention vhost layout so the sites/maintenance features work
# out of the box, then capture the pristine config as the seed template
# (used when /etc/nginx is bind-mounted empty).
RUN set -eux; \
    mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled /etc/nginx/modules-enabled; \
    if [ -f /etc/nginx/conf.d/default.conf ]; then \
        mv /etc/nginx/conf.d/default.conf /etc/nginx/sites-available/default.conf; \
        ln -s ../sites-available/default.conf /etc/nginx/sites-enabled/default.conf; \
    fi; \
    grep -q 'sites-enabled' /etc/nginx/nginx.conf || \
        sed -i 's|include /etc/nginx/conf.d/\*.conf;|include /etc/nginx/conf.d/*.conf;\n    include /etc/nginx/sites-enabled/*;|' /etc/nginx/nginx.conf; \
    grep -q 'sites-enabled' /etc/nginx/nginx.conf; \
    mkdir -p /etc/nginx/streams-available /etc/nginx/streams-enabled; \
    grep -q 'streams-enabled' /etc/nginx/nginx.conf || \
        printf '\nstream {\n    include /etc/nginx/streams-enabled/*;\n}\n' >> /etc/nginx/nginx.conf; \
    grep -q 'streams-enabled' /etc/nginx/nginx.conf; \
    mkdir -p /usr/local/etc/nginx; \
    cp -a /etc/nginx/. /usr/local/etc/nginx/; \
    mkdir -p /var/lib/lightngx /docker-entrypoint.d /usr/share/lightngx/conf

COPY --from=build /out/lightngx /usr/local/bin/lightngx
COPY docker/entrypoint.sh    /usr/local/bin/lightngx-entrypoint
COPY docker/integrations.sh  /docker-entrypoint.d/10-integrations.sh
RUN chmod 755 /usr/local/bin/lightngx-entrypoint /usr/local/bin/lightngx \
              /docker-entrypoint.d/10-integrations.sh

ENV LN_SUPERVISE=true

# The nginx base image sets STOPSIGNAL SIGQUIT for its own master process,
# but PID 1 here is lightngx, which shuts down (itself and nginx) on
# SIGTERM. It handles SIGQUIT too, so either value works; SIGTERM states
# the intent.
STOPSIGNAL SIGTERM

EXPOSE 80 443 9000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s \
    CMD ["/usr/local/bin/lightngx", "health"]

ENTRYPOINT ["/usr/local/bin/lightngx-entrypoint"]

#############################################################
# Target: full — light + CrowdSec bouncer, VTS, lua-resty-openidc, lua-resty-acme
#############################################################
FROM light AS full

# Downstream module install relies on the nginx.org modules-path; fail the
# build if the base ever changes it.
RUN set -eux; \
    MODPATH="$(nginx -V 2>&1 | grep -oE -- '--modules-path=[^ ]+' | sed 's/.*=//')"; \
    [ "${MODPATH:-/usr/lib/nginx/modules}" = "/usr/lib/nginx/modules" ]

# LuaFileSystem lets the ACME file adapter enumerate certificates for renewal.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends lua-cjson lua-filesystem; \
    rm -rf /var/lib/apt/lists/*

# Link Debian's Lua 5.1 modules from the multiarch directory into LuaJIT's cpath.
COPY --from=builder /assets/modules /tmp/mods
COPY --from=builder /assets/luajit  /tmp/luajit
RUN set -eux; \
    MODPATH=/usr/lib/nginx/modules; \
    mkdir -p "$MODPATH"; \
    install -m644 /tmp/mods/ndk_http_module.so                      "$MODPATH/"; \
    install -m644 /tmp/mods/ngx_http_lua_module.so                  "$MODPATH/"; \
    install -m644 /tmp/mods/ngx_http_vhost_traffic_status_module.so "$MODPATH/"; \
    install -d /usr/local/lib; \
    cp -a /tmp/luajit/libluajit-5.1.so* /usr/local/lib/; \
    mkdir -p /usr/local/share/luajit-2.1; \
    cp -a /tmp/luajit/share/. /usr/local/share/luajit-2.1/; \
    ldconfig; \
    install -d /usr/local/lib/lua/5.1; \
    for lib in cjson lfs; do \
        so="$(find /usr/lib -path "*/lua/5.1/$lib.so" -print -quit)"; \
        test -n "$so"; \
        ln -sf "$so" "/usr/local/lib/lua/5.1/$lib.so"; \
    done; \
    rm -rf /tmp/mods /tmp/luajit

# Vendored pure-lua deps onto LuaJIT's default search path (the CrowdSec
# snippet's lua_package_path ends with `;;`): resty.core/-lrucache
# (mandatory for the module), resty.http/-string (bouncer), and the
# OIDC and ACME dependencies.
COPY --from=builder /assets/luaresty/              /usr/local/share/lua/5.1/
COPY --from=assets  /assets/luatree/share/lua/5.1/ /usr/local/share/lua/5.1/
COPY --from=assets  /assets/luatree/lib/lua/5.1/   /usr/local/lib/lua/5.1/

# CrowdSec bouncer at the baremetal `apt install` paths: lua at
# /usr/lib/crowdsec/lua, ban/captcha templates at /var/lib/crowdsec/lua/
# templates (with pristine copies at /usr/share/crowdsec/lua-templates.dist
# so an empty bind mount can be re-seeded), bouncer config at
# /etc/crowdsec/bouncers/. The nginx snippet goes to the integrations dist
# dir — only seeded into conf.d when CROWDSEC_LAPI_KEY is set.
COPY --from=assets /assets/bouncer /tmp/bouncer
RUN set -eux; \
    mkdir -p /usr/lib/crowdsec/lua /var/lib/crowdsec/lua/templates \
             /usr/share/crowdsec/lua-templates.dist \
             /etc/crowdsec/bouncers /usr/share/lightngx/conf; \
    cp -r /tmp/bouncer/lua/. /usr/lib/crowdsec/lua/; \
    cp /tmp/bouncer/templates/*.html /var/lib/crowdsec/lua/templates/; \
    cp /tmp/bouncer/templates/*.html /usr/share/crowdsec/lua-templates.dist/; \
    sed 's|/usr/local/lua/crowdsec/|/usr/lib/crowdsec/lua/|' /tmp/bouncer/crowdsec_nginx.conf \
        > /usr/share/lightngx/conf/crowdsec_nginx.conf; \
    grep -qF "lua_package_path '/usr/lib/crowdsec/lua/?.lua;;';" /usr/share/lightngx/conf/crowdsec_nginx.conf; \
    # The snippet ships lua_ssl_trusted_certificate but no
    # lua_ssl_verify_depth, so the lua-nginx default of 1 applies to all
    # lua cosocket TLS. Depth 1 permits one intermediate; modern Let's
    # Encrypt chains carry two, so cold discovery to a public-cert LAPI
    # fails with OpenSSL error 20 even though the root IS trusted. Bump to
    # 5 — verification itself stays on. Fail the build if the anchor ever
    # disappears (a silent miss would reship the bug).
    sed -i '/lua_ssl_trusted_certificate/a lua_ssl_verify_depth 5;' \
        /usr/share/lightngx/conf/crowdsec_nginx.conf; \
    grep -q lua_ssl_verify_depth /usr/share/lightngx/conf/crowdsec_nginx.conf; \
    cp /tmp/bouncer/crowdsec-nginx-bouncer.conf /etc/crowdsec/bouncers/; \
    rm -rf /tmp/bouncer

# Integration drop-ins (dist copies, seeded on demand) + load_module files,
# image-owned outside /etc/nginx so bind mounts can't hide them.
COPY docker/conf/              /usr/share/lightngx/conf/
COPY docker/modules-available/ /usr/share/nginx/modules-available/

# nginx -t checks the module ABI but skips init_by_lua. Start a listener-free
# nginx as well so a missing runtime dependency fails the image build.
RUN set -eux; \
    MODPATH=/usr/lib/nginx/modules; \
    { \
      echo "load_module $MODPATH/ndk_http_module.so;"; \
      echo "load_module $MODPATH/ngx_http_lua_module.so;"; \
      echo "load_module $MODPATH/ngx_http_vhost_traffic_status_module.so;"; \
      echo "worker_processes 1; pid /tmp/probe.pid; events{}"; \
      echo "http{ vhost_traffic_status_zone; lua_shared_dict d 1m;"; \
      echo "      lua_package_path '/usr/lib/crowdsec/lua/?.lua;;';"; \
      echo "      lua_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;"; \
      echo "      init_by_lua_block {"; \
      echo "          require 'crowdsec'; require 'resty.string'; require 'resty.openidc'"; \
      echo "          require 'ngx.ssl'; require 'resty.lock'; require 'cjson.safe'"; \
      echo "          require 'resty.acme.storage.file'; assert(require('lfs').dir)"; \
      echo "          local acme = require 'resty.acme.autossl'"; \
      echo "          assert(acme.get_certkey and acme.update_cert and acme.ssl_certificate)"; \
      echo "      } }"; \
    } > /tmp/probe.conf; \
    nginx -t -c /tmp/probe.conf; \
    nginx -c /tmp/probe.conf; \
    nginx -s quit -c /tmp/probe.conf; \
    rm /tmp/probe.conf; \
    echo "modules load + lua deps resolve — OK"

EXPOSE 9113
