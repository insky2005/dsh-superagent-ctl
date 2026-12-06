# dsh-superagent 镜像：构建时预装 dsh CLI / bundle，运行时只做一次 init。
ARG NODE_IMAGE=node:22-bookworm-slim

FROM ${NODE_IMAGE} AS cli
RUN mkdir -p /src/lib /src/scripts
COPY lib/superagent.sh /src/lib/superagent.sh
COPY scripts/build-cli.sh /src/scripts/build-cli.sh
RUN bash /src/scripts/build-cli.sh /out/dshsactl

FROM ${NODE_IMAGE}

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# apt 源：默认国内镜像；--build-arg APT_MIRROR= 可跳过替换，或指定其他镜像。
ARG APT_MIRROR=mirrors.aliyun.com
RUN if [ -n "${APT_MIRROR}" ]; then \
      case "${APT_MIRROR}" in \
        http://*|https://*) mirror="${APT_MIRROR%/}" ;; \
        *) mirror="http://${APT_MIRROR}" ;; \
      esac; \
      find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -print0 \
        | xargs -0 sed -i -E "s#https?://(deb|security)\.debian\.org#${mirror}#g"; \
    fi \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates curl git python3 tmux procps tar gzip unzip xz-utils \
      openssh-client tini \
 && rm -rf /var/lib/apt/lists/*

ARG NPM_REGISTRY=https://registry.npmmirror.com/
ARG GH_VERSION=2.106.1

RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) gharch=amd64 ;; \
      arm64) gharch=arm64 ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --retry 5 --retry-delay 2 \
      "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${gharch}.tar.gz" \
      -o /tmp/gh.tgz; \
    tar -xzf /tmp/gh.tgz -C /tmp; \
    install -m 755 "/tmp/gh_${GH_VERSION}_linux_${gharch}/bin/gh" /usr/local/bin/gh; \
    rm -rf /tmp/gh.tgz "/tmp/gh_${GH_VERSION}_linux_${gharch}"

RUN npm install -g pnpm@11.7.0 --registry="${NPM_REGISTRY}" --no-audit --no-fund

# 面向使用者的访问代理：密码登录 + 自动注入 dsh launch token，保留 loopback 模型。
RUN mkdir -p /opt/dsh-proxy \
 && npm install --prefix /opt/dsh-proxy http-proxy@1.18.1 \
      --registry="${NPM_REGISTRY}" --no-audit --no-fund >/dev/null

# 工具放在镜像层 /opt，不放进 /data；已有命名卷不会把预装工具盖掉。
ENV SA_TOOLCHAIN=/opt/dshsa/toolchain \
    SA_TOOLS=/opt/dshsa/bin

# 依赖预装层：只依赖版本参数，与 dshsactl 解耦；改 lib 不会重装 dsh CLI / 来源 CLI。
ARG DSH_VERSION=0.2.1-rc.3
ARG DSH_SUPERAGENT_INSTALL_SOURCES=github,dingtalk,cnb,feishu
COPY docker/preinstall.cjs /usr/local/bin/preinstall.cjs
RUN DSH_VERSION="${DSH_VERSION}" \
    NPM_REGISTRY="${NPM_REGISTRY}" \
    DSH_SOURCES="${DSH_SUPERAGENT_INSTALL_SOURCES}" \
    node /usr/local/bin/preinstall.cjs

COPY --from=cli /out/dshsactl /usr/local/bin/dshsactl
COPY docker/dsh-proxy.cjs /usr/local/bin/dsh-proxy.cjs
COPY docker/docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY docker/healthcheck.sh /usr/local/bin/docker-healthcheck.sh
RUN chmod 755 /usr/local/bin/dshsactl /usr/local/bin/docker-entrypoint.sh \
      /usr/local/bin/docker-healthcheck.sh /usr/local/bin/dsh-proxy.cjs

# init 相关默认值都可以用 --build-arg 覆盖；运行时同名环境变量仍可覆盖。
ARG DSH_SUPERAGENT_SOURCES=github
ARG SA_PORT=3082
ARG SA_HOST=127.0.0.1
ARG DSH_SUPERAGENT_RELEASES_BASE=https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download
ARG DSH_SUPERAGENT_RELEASE=

ENV DSH_SUPERAGENT_HOME=/data \
    DSH_SUPERAGENT_PROFILE=superagent \
    SA_PNPM_STORE_DIR=/data/.pnpm-store \
    DSH_SUPERAGENT_DOCUMENTS_DIR=/data/workspaces \
    SA_DSH_VERSION=${DSH_VERSION} \
    DSH_SUPERAGENT_SOURCES=${DSH_SUPERAGENT_SOURCES} \
    SA_PORT=${SA_PORT} \
    SA_HOST=${SA_HOST} \
    DSH_SUPERAGENT_NPM_REGISTRY=${NPM_REGISTRY} \
    DSH_SUPERAGENT_RELEASES_BASE=${DSH_SUPERAGENT_RELEASES_BASE}

# 预安装：镜像里装好全部来源工具和 bundle；运行时用 DSH_SUPERAGENT_SOURCES 只切换启用状态。
RUN set -eux; \
    mkdir -p /data; \
    export DSH_SUPERAGENT_SOURCES="${DSH_SUPERAGENT_INSTALL_SOURCES}"; \
    if [ -n "${DSH_SUPERAGENT_RELEASE}" ]; then \
      dshsactl init --release "${DSH_SUPERAGENT_RELEASE}"; \
    else \
      dshsactl init; \
    fi; \
    for pair in github:gh-agent cnb:cnb-api dingtalk:dws feishu:lark-cli; do \
      src="${pair%%:*}"; tool="${pair##*:}"; \
      case ",${DSH_SUPERAGENT_INSTALL_SOURCES}," in \
        *",${src},"*) [ -x "${SA_TOOLS}/${tool}" ] || { echo "缺少预装工具：${tool}" >&2; exit 1; } ;; \
      esac; \
    done; \
    rm -rf /data/.npm-cache /root/.npm /tmp/*

# 命名卷首次创建时会复制镜像里的 /data；空 bind mount 则由入口重新 init。
VOLUME ["/data"]

WORKDIR /data
EXPOSE 3082
STOPSIGNAL SIGINT

HEALTHCHECK --interval=30s --timeout=5s --start-period=300s --retries=3 \
  CMD ["/usr/local/bin/docker-healthcheck.sh"]

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/docker-entrypoint.sh"]
CMD []
