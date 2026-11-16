FROM debian:stable-slim

ENV DEBIAN_FRONTEND=noninteractive

# Debian's slim images drop docs at unpack time via dpkg path-exclude rules, so
# man-db alone gets you the reader with nothing to read. Delete the rules (they
# also strip /usr/share/groff, which man needs to render), then reinstall every
# package the base image already unpacked so their pages come back. Must stay the
# first layer: everything installed below then keeps its man pages for free.
RUN rm -f /etc/dpkg/dpkg.cfg.d/docker /etc/dpkg/dpkg.cfg.d/excludes \
    && apt-get update \
    && apt-get install -y --reinstall \
        $(dpkg-query -f '${binary:Package} ${db:Status-Status}\n' -W \
          | awk '$2 == "installed" { print $1 }') \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Build- and config-critical packages (rarely change; needed by later stages —
# Ruby/Node build deps, apt-key tooling, chsh, sshd config). Keep this layer stable
# so edits below don't invalidate the expensive Ruby compile.
RUN apt update && apt install -y --no-install-recommends \
    ca-certificates curl gnupg git unzip \
    build-essential pkg-config libssl-dev libsasl2-2 libnss3 \
    zlib1g-dev libyaml-dev libffi-dev libreadline-dev libgdbm-dev \
    zsh openssh-server python3 python3-pip \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Set default shell to zsh
RUN chsh -s $(which zsh) root

# Install GitHub CLI
RUN mkdir -p -m 755 /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
       -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
       > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y gh \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Set up SSH
RUN mkdir -p /etc/ssh /root/.ssh \
    && chmod 700 /root /root/.ssh \
    && sed -i 's/^[#[:space:]]*PermitRootLogin.*$/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config \
    && sed -i 's/^[#[:space:]]*PasswordAuthentication.*$/PasswordAuthentication no/' /etc/ssh/sshd_config \
    && sed -i 's/^[#[:space:]]*AllowTcpForwarding.*$/AllowTcpForwarding yes/' /etc/ssh/sshd_config \
    && sed -i 's/^[#[:space:]]*PubkeyAuthentication.*$/PubkeyAuthentication yes/' /etc/ssh/sshd_config \
    && sed -i 's/^[#[:space:]]*X11Forwarding.*$/X11Forwarding no/' /etc/ssh/sshd_config

# Install fnm + Node 24 (default; per-project switching via .node-version/.nvmrc)
ENV FNM_DIR=/usr/local/fnm
ENV PATH="$FNM_DIR:$FNM_DIR/aliases/default/bin:$PATH"
RUN curl -fsSL https://fnm.vercel.app/install | bash -s -- --install-dir "$FNM_DIR" --skip-shell \
    && fnm install 24 \
    && fnm default 24 \
    && printf 'export FNM_DIR=%s\nexport PATH="$FNM_DIR:$FNM_DIR/aliases/default/bin:$PATH"\n' "$FNM_DIR" \
        > /etc/profile.d/fnm.sh

# Agent CLIs (claude, codex, grok, opencode, omp, openclaw) and herdr are installed at runtime by
# entrypoint.sh, because they live in /root — the home volume — and self-heal on
# any volume (fresh or existing). Here we only put their bin dirs on PATH for SSH
# login shells (sshd doesn't inherit the Docker ENV); harmless before they exist.
RUN printf 'export PATH="$HOME/.local/bin:$HOME/.grok/bin:$HOME/.opencode/bin:$HOME/.openclaw/bin:$PATH"\n' \
        > /etc/profile.d/agents.sh

# profile.d is only sourced by *login* shells; tmux (and other) interactive shells
# are non-login, so load it for them too. Also run fnm's cd-hook here in the native
# shell — it can't go in profile.d, which zsh sources under sh-emulation (breaks the
# zsh-flavored `fnm env` output, esp. with extendedglob). Runs before ~/.zshrc.
RUN printf '\nfor f in /etc/profile.d/*.sh; do [ -r "$f" ] && . "$f"; done\ncommand -v fnm >/dev/null && eval "$(fnm env --use-on-cd)"\n' \
    | tee -a /etc/zsh/zshrc >> /etc/bash.bashrc

# devcontainers CLI (no standalone installer; stays an npm global on the default Node)
RUN npm install -g @devcontainers/cli

# Enable pnpm via corepack (bundled with Node 24)
RUN corepack enable && corepack prepare pnpm@latest --activate

# Install Docker engine (docker-in-docker; requires privileged container)
RUN install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo \"$VERSION_CODENAME\") stable" \
        > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Install rbenv + ruby-build (Ruby version manager)
ENV RBENV_ROOT=/usr/local/rbenv
RUN git clone --depth 1 https://github.com/rbenv/rbenv.git "$RBENV_ROOT" \
    && git clone --depth 1 https://github.com/rbenv/ruby-build.git "$RBENV_ROOT/plugins/ruby-build" \
    && printf 'export RBENV_ROOT=%s\nexport PATH="$RBENV_ROOT/bin:$RBENV_ROOT/shims:$PATH"\neval "$(rbenv init -)"\n' "$RBENV_ROOT" \
        > /etc/profile.d/rbenv.sh

# Bake in Ruby versions (4.0.5 as default; 3.4.3 for legacy projects via .ruby-version)
ENV PATH="$RBENV_ROOT/bin:$RBENV_ROOT/shims:$PATH"
RUN rbenv install 4.0.5 \
    && rbenv install 3.4.3 \
    && rbenv global 4.0.5

# Install Bun (standalone runtime/pkg-manager; independent of fnm/Node/pnpm).
# Placed late so adding/bumping it doesn't invalidate the Ruby-compile cache.
ENV BUN_INSTALL=/usr/local/bun
ENV PATH="$BUN_INSTALL/bin:$PATH"
RUN curl -fsSL https://bun.sh/install | bash -s "bun-v1.3.14" \
    && printf 'export BUN_INSTALL=%s\nexport PATH="$BUN_INSTALL/bin:$PATH"\n' "$BUN_INSTALL" \
        > /etc/profile.d/bun.sh \
    # profile.d only covers login/interactive shells and sshd doesn't inherit
    # the Docker ENV, so non-interactive `ssh dev <cmd>` (and scripts it runs,
    # e.g. voiceline-daemon.sh) would not find bun. /usr/local/bin is on every
    # default PATH.
    && ln -s "$BUN_INSTALL/bin/bun" /usr/local/bin/bun \
    && ln -s "$BUN_INSTALL/bin/bunx" /usr/local/bin/bunx

# Convenience CLI tools — no build dependents, so they live here at the cheap tail.
# Add/remove tools on this line and only this layer (+ the COPY below) rebuilds;
# the Ruby compile and everything above stays cached.
RUN apt-get update && apt-get install -y --no-install-recommends \
    tmux sudo less neovim jq htop ranger eza man-db manpages cron pipx \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Vercel CLI. An npm global on the default Node, so it lands in $FNM_DIR (baked
# into the image, not the /root volume) and is on PATH for login shells already.
# Auth is per-user state under /root, so `vercel login` survives restarts.
RUN npm install -g vercel

# Orca's Debian package includes its CLI; Xvfb and Electron libraries are needed
# even for headless `orca serve`. Keep this after the expensive build layers.
ARG ORCA_VERSION=1.4.197
RUN arch="$(dpkg --print-architecture)" \
    && curl -fSL --retry 3 "https://github.com/stablyai/orca/releases/download/v${ORCA_VERSION}/orca-ide_${ORCA_VERSION}_${arch}.deb" \
        -o /tmp/orca.deb \
    && apt-get update \
    && apt-get install -y --no-install-recommends /tmp/orca.deb \
        file xvfb libgtk-3-0t64 libnss3 libatk1.0-0t64 libatk-bridge2.0-0t64 \
        libgbm1 libasound2t64 libxtst6 libcups2t64 libdrm2 libxkbcommon0 \
        libpango-1.0-0 libcairo2 libatspi2.0-0t64 libxcomposite1 libxdamage1 \
        libxfixes3 libxrandr2 libxrender1 libx11-xcb1 libxcb-dri3-0 libxss1 \
    && test -x /usr/bin/orca-ide \
    && ln -s /usr/bin/orca-ide /usr/local/bin/orca \
    && orca --version \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/orca.deb

# Restricted `herdr-bridge` user for the ai-zone VM's reverse unix-socket forward
# (voiceline <-> the VM's herdr). Kept at the tail so it never invalidates the Ruby
# compile; sshd config lives in the script. The key itself is published at boot.
COPY herdr-bridge.sh /usr/local/sbin/herdr-bridge
RUN chmod 0755 /usr/local/sbin/herdr-bridge \
    && /usr/local/sbin/herdr-bridge install \
    && sshd -t

# Start
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
CMD ["/entrypoint.sh"]
