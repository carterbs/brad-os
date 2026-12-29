# syntax=docker/dockerfile:1
ARG OTEL_COLLECTOR_IMAGE=ghcr.io/open-telemetry/opentelemetry-collector-releases/opentelemetry-collector-contrib:0.167.0@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0
FROM ${OTEL_COLLECTOR_IMAGE}

COPY --chmod=0644 config.yaml /etc/otelcol-contrib/config.yaml
