# Self-healing (step 12). One image, two containers: the remediator (decides) and the executor (restarts).
FROM python:3.12-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY playbook.py remediator.py executor.py test_playbook.py ./

# The remediator runs as a normal user. The executor overrides this to root in docker-compose.yml,
# because it alone needs the Docker socket.
RUN useradd --create-home appuser && mkdir /data && chown appuser /data
USER appuser
ENV PYTEST_ADDOPTS="-p no:cacheprovider"

CMD ["python", "-u", "remediator.py"]
