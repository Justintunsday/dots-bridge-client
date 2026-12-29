FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    DATA_DIR=/data \
    DOTS_BRIDGE_HOST=0.0.0.0 \
    PORT=8765 \
    ENABLE_OPENAI_CONNECTOR=true

RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    ca-certificates \
    curl \
    && rm -rf /var/lib/apt/lists/*

# Run as non-root user for security.
RUN useradd --create-home --uid 1000 dots \
    && mkdir -p /app /data \
    && chown -R dots:dots /app /data

WORKDIR /app

# Install upstream uezo/dots-bridge without modifying its core implementation.
RUN pip install --no-cache-dir --upgrade pip \
    && pip install --no-cache-dir "dots-bridge @ git+https://github.com/uezo/dots-bridge.git"

COPY --chown=dots:dots deploy/server.py /app/server.py
COPY --chown=dots:dots deploy/generate_secrets.py /app/generate_secrets.py
COPY --chown=dots:dots LICENSE /app/LICENSE

USER dots

EXPOSE 8765

VOLUME ["/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
    CMD curl -fsS "http://127.0.0.1:${PORT:-8765}/health" >/dev/null || exit 1

CMD ["python", "/app/server.py"]
