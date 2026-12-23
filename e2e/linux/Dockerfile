# A disposable Linux desktop: builds the host, then lets it capture and control
# a real X11 session with real windows.
FROM rust:1-trixie
# The prebuilt libwebrtc needs clang 21 or newer, which only testing carries.
RUN echo 'deb http://deb.debian.org/debian sid main' > /etc/apt/sources.list.d/sid.list \
  && printf 'Package: *\nPin: release a=unstable\nPin-Priority: 100\n' > /etc/apt/preferences.d/sid
RUN apt-get update && apt-get install -y --no-install-recommends -t sid clang-21 lld-21 && apt-get install -y --no-install-recommends \
    cmake pkg-config libglib2.0-dev libva-dev libdrm-dev libgbm-dev libx11-dev libxext-dev libxfixes-dev libxdamage-dev \
    libxrandr-dev libxcomposite-dev libxtst-dev libwayland-dev libxkbcommon-dev libpipewire-0.3-dev \
    xvfb x11-utils xauth xterm xdotool xclip openbox procps && rm -rf /var/lib/apt/lists/*
ENV CC=clang-21 CXX=clang++-21
WORKDIR /src
