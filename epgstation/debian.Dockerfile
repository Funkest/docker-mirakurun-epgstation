FROM epgstation-prod-backup:pre-fork AS ffmpeg-donor

FROM ghcr.io/funkest/epgstation-fork:debian
RUN apt-get update && \
    apt-get -y install libasound2 libass9 libvdpau1 libva-x11-2 libva-drm2 \
      libxcb-shm0 libxcb-xfixes0 libxcb-shape0 libvorbisenc2 libtheora0 \
      libaribb24-dev yasm libx264-dev libmp3lame-dev libopus-dev libvpx-dev \
      libx265-dev libnuma-dev && \
    apt-get clean && rm -rf /var/lib/apt/lists/*
COPY --from=ffmpeg-donor /usr/local/bin/ffmpeg /usr/local/bin/ffprobe /usr/local/bin/
