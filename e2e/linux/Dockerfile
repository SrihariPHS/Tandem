# A disposable Linux desktop: builds the host, then lets it capture and control
# a real X11 session with real windows.
FROM rust:1-trixie
RUN apt-get update && apt-get install -y --no-install-recommends \
    clang lld cmake pkg-config libglib2.0-dev libva-dev libdrm-dev libgbm-dev libx11-dev libxext-dev libxfixes-dev libxdamage-dev \
    libxrandr-dev libxcomposite-dev libxtst-dev libwayland-dev libxkbcommon-dev libpipewire-0.3-dev \
    xvfb x11-utils xauth xterm xdotool xclip openbox procps && rm -rf /var/lib/apt/lists/*
WORKDIR /src
