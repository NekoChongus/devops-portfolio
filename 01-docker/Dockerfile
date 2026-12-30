# syntax=docker/dockerfile:1
# ---------------------------------------------------------------------------
# Image for the Flask + MySQL two-tier application.
#
# Build:  docker build -t flask-mysql-app:1.0.0 .
# Run:    see scripts/run-container.sh or docker-compose.yml
# ---------------------------------------------------------------------------

# python:3.13-slim is a small Debian-based image that matches the Python
# version the app targets. "slim" keeps the image small, and Debian (unlike
# Alpine) ships glibc, so binary wheels for cryptography install without a
# compiler.
FROM python:3.13-slim

# PYTHONDONTWRITEBYTECODE: do not write .pyc files into the container layer.
# PYTHONUNBUFFERED: send logs straight to stdout/stderr so "docker logs" works.
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# All following instructions run from /app inside the image.
WORKDIR /app

# Create a dedicated, unprivileged system user. The application has no reason
# to run as root: if the Flask process is compromised, the attacker gets only
# this user's limited permissions inside the container.
RUN groupadd --system appuser \
    && useradd --system --gid appuser --no-create-home --shell /usr/sbin/nologin appuser

# Copy only requirements.txt first. This layer is cached and only re-runs when
# the dependency list changes, not every time app.py is edited.
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

# Copy the application source and the templates Flask renders.
# --chown makes the files readable by the unprivileged user we switch to next.
COPY --chown=appuser:appuser app.py ./
COPY --chown=appuser:appuser templates ./templates

# Drop root before the container starts.
USER appuser

# Documentation of the port the app listens on. EXPOSE does not publish the
# port; publishing happens with "docker run -p" or Compose "ports:".
EXPOSE 5000

# Docker checks /health every 30s. The app's /health endpoint does not touch
# MySQL on purpose, so a database outage does not mark the web container
# unhealthy. Uses Python's standard library because slim images have no curl.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=3)"]

# Gunicorn is the production-style WSGI server. Flask's built-in development
# server (python app.py) is never used here, and debug mode stays off.
# "--access-logfile -" sends access logs to stdout so they show up in
# "docker logs". app:app means "module app.py, variable app".
CMD ["gunicorn", \
     "--bind", "0.0.0.0:5000", \
     "--workers", "2", \
     "--timeout", "30", \
     "--access-logfile", "-", \
     "--error-logfile", "-", \
     "app:app"]
