FROM python:3.12-slim

ENV PYTHONUNBUFFERED=1

WORKDIR /app

# aria2 is optional (YTDLP_EXTERNAL_DOWNLOADER=aria2) and helps when a single
# connection is throttled. ffmpeg merges video+audio and converts MP3.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg aria2 curl unzip ca-certificates \
    && curl -fsSL https://github.com/denoland/deno/releases/latest/download/deno-x86_64-unknown-linux-gnu.zip -o /tmp/deno.zip \
    && unzip /tmp/deno.zip -d /usr/local/bin \
    && chmod +x /usr/local/bin/deno \
    && rm -f /tmp/deno.zip \
    && apt-get purge -y curl unzip \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt gunicorn

COPY . .

RUN mkdir -p downloads

EXPOSE 10000

CMD ["sh", "-c", "exec gunicorn --bind 0.0.0.0:${PORT:-10000} --workers 1 --threads 8 --timeout 600 --access-logfile - --error-logfile - app:app"]
