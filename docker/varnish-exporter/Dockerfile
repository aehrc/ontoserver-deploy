# ---------------------------------------
# 1) Build stage: compile prometheus_varnish_exporter
# ---------------------------------------
FROM golang:1.26 AS builder
WORKDIR /src

# Use the jonnenauha exporter v1.6.1 (Cloud Monitoring requires ≥1.6.1).
# It is built as a dependency of a throwaway module, not with `go install`, so that
# client_golang can be raised past CVE-2022-21698 (upstream still pins v1.11.0).
RUN go mod init build \
 && go get github.com/jonnenauha/prometheus_varnish_exporter@1.6.1 \
           github.com/prometheus/client_golang@v1.11.1 \
 && CGO_ENABLED=0 go build -o /go/bin/prometheus_varnish_exporter \
           github.com/jonnenauha/prometheus_varnish_exporter

# ---------------------------------------
# 2) Final image: Varnish 9.1 + exporter binary
# ---------------------------------------
# Keep this on the same version as varnish.image in charts/ontoserver-extras: varnishstat reads
# the shared memory written by varnishd in the neighbouring container.
FROM varnish:9.1.1
# Copy the compiled exporter into /usr/local/bin
COPY --from=builder /go/bin/prometheus_varnish_exporter /usr/local/bin/

# Expose exporter port (9131) so Kubernetes Service can route to it
EXPOSE 9131

# Default entrypoint just runs the exporter; we'll override in Deployment to run as a sidecar
ENTRYPOINT ["/usr/local/bin/prometheus_varnish_exporter"]
