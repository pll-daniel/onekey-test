# Active quality probes for the three upstream providers.
# The exporter only needs the Python standard library, so the image stays small
# and there is no build toolchain to maintain.
FROM python:3.12-alpine

WORKDIR /app
COPY exporter.py /app/exporter.py

# No privileges needed: the exporter only makes outbound requests and serves
# /metrics on 9402.
USER 10001:10001
EXPOSE 9402
ENTRYPOINT ["python", "-u", "/app/exporter.py"]
