# pr-bridge image: stdlib Python, no pip installs, non-root, read-only root fs.
# Built offline by `scripts/bootstrap.sh --only build` (tag localhost/pr-bridge:<src12>), loaded with `kind load docker-image`.
FROM python:3.13-alpine@sha256:2dafa4c95926379dcc636436837cce19e084c7c42cf65f141e011529febca06e
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PORT=8080
COPY bridge.py selftest.py /app/
USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["python", "/app/bridge.py"]
