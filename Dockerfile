FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1
ENV DENO_NO_PROMPT=1 DENO_NO_UPDATE_CHECK=1 BGUTIL_SERVER_HOME=/opt/bgutil-ytdlp-pot-provider/server

WORKDIR /app

# aria2 is optional (YTDLP_EXTERNAL_DOWNLOADER=aria2) and helps when a single
# connection is throttled. ffmpeg merges video+audio and converts MP3.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg aria2 curl unzip ca-certificates git \
    libcairo2 libpango-1.0-0 libjpeg62-turbo libgif7 librsvg2-2 libfontconfig1 \
    && curl -fsSL https://github.com/denoland/deno/releases/latest/download/deno-x86_64-unknown-linux-gnu.zip -o /tmp/deno.zip \
    && unzip /tmp/deno.zip -d /usr/local/bin \
    && chmod +x /usr/local/bin/deno \
    && rm -f /tmp/deno.zip \
    && apt-get purge -y curl unzip \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

# bgutil PO Token provider (script mode via deno): required for datacenter IPs.
# The pip plugin version and this server tag must match (see requirements.txt).
RUN git clone --depth 1 --branch 2.0.2 https://github.com/Brainicism/bgutil-ytdlp-pot-provider.git /opt/bgutil-ytdlp-pot-provider \
    && cd /opt/bgutil-ytdlp-pot-provider/server \
    && deno install --allow-scripts=npm:canvas --frozen \
    && deno cache --frozen src/generate_once.ts \
    && apt-get purge -y git \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt gunicorn

COPY . .

RUN mkdir -p downloads

EXPOSE 10000

CMD ["sh", "-c", "exec gunicorn --bind 0.0.0.0:${PORT:-10000} --workers 1 --threads 8 --timeout 600 --access-logfile - --error-logfile - app:app"]
