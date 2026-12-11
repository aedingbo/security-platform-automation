# Integration service: consumes security events from MQTT, normalizes and de-duplicates them,
# stores them in SQLite, and serves them over a REST API.
FROM python:3.12-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app ./app
COPY tests ./tests

# Run as a normal user, not root: if the service is ever compromised, the attacker is not root.
RUN useradd --create-home appuser && mkdir /data && chown appuser /data
USER appuser
# The app folder is read-only for appuser, so pytest must not try to write its cache there.
ENV PYTEST_ADDOPTS="-p no:cacheprovider"

EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
