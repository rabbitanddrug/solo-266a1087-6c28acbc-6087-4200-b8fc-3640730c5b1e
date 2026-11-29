FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8000

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py sim.py tunnel.py protocol.py ./
COPY templates ./templates
COPY static ./static

# Run as an unprivileged user; the app only needs local UDP sockets.
RUN useradd --create-home --uid 10001 appuser && chown -R appuser:appuser /app
USER appuser

EXPOSE 8000

# One worker: the simulation owns in-process UDP sockets and all state.
# Threads give the web UI concurrency while the tunnel loop runs in its own
# background thread.  No preload: the simulation must live in the served
# worker process (gunicorn imports app per worker by default).
CMD ["gunicorn", "--workers", "1", "--threads", "8", "--timeout", "120", "--access-logfile", "-", "--bind", "0.0.0.0:8000", "app:app"]
