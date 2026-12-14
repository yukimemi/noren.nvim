# VHS v0.12.0 can exit successfully without writing a GIF; keep the working pin.
FROM ghcr.io/charmbracelet/vhs:v0.11.0

RUN apt-get update && apt-get install -y --no-install-recommends bash ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && bash -c '((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4)))'

ARG NVIM_VERSION=v0.11.4
RUN curl -fsSL --retry 5 -o /tmp/nvim.tar.gz \
        "https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}/nvim-linux-x86_64.tar.gz" \
    && tar -xzf /tmp/nvim.tar.gz -C /opt \
    && ln -s /opt/nvim-linux-x86_64/bin/nvim /usr/local/bin/nvim \
    && rm /tmp/nvim.tar.gz \
    && test "$(fc-match -f '%{family}' 'DejaVu Sans Mono')" = 'DejaVu Sans Mono'

ENV LANG=C.UTF-8 \
    HOME=/demo-home \
    XDG_CONFIG_HOME=/demo-home/config \
    XDG_DATA_HOME=/demo-home/data \
    XDG_STATE_HOME=/demo-home/state \
    XDG_CACHE_HOME=/demo-home/cache
COPY bashrc /demo-home/.bashrc
WORKDIR /out
