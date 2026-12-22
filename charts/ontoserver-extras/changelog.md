# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0](https://github.com/aehrc/ontoserver-deploy/compare/ontoserver-extras-v0.1.2...ontoserver-extras-v0.2.0) (2026-12-22)


### Added

* **ontoserver-extras:** default to Varnish 9.1.1 ([b337340](https://github.com/aehrc/ontoserver-deploy/commit/b337340e3e2ed78bb0621fcda19fd63e042d7678))


### Fixed

* **ontoserver-extras:** send Varnish's own span ID to the trace collector ([1427e58](https://github.com/aehrc/ontoserver-deploy/commit/1427e581123a18222dd934c09d8f166fd6a2d555))
* **ontoserver-extras:** use VCL that Varnish 9 still accepts ([b52db19](https://github.com/aehrc/ontoserver-deploy/commit/b52db1982d7b8cdd3e11cecbd99c4ef64263360c))


### Documentation

* **ontoserver-extras:** regenerate README for the new image defaults ([1f7cab2](https://github.com/aehrc/ontoserver-deploy/commit/1f7cab2c62d5a609db68fd7704bdf34d561ca623))

## [0.1.2](https://github.com/aehrc/ontoserver-deploy/compare/ontoserver-extras-0.1.1...ontoserver-extras-v0.1.2) (2026-08-13)


### Fixed

* exclude changelog.md by name instead of a helmignore negation ([38cc427](https://github.com/aehrc/ontoserver-deploy/commit/38cc427ba61bcc68407c49bb5976c3662bcce163))
* unignore README.md in helm packages ([1bdcd4e](https://github.com/aehrc/ontoserver-deploy/commit/1bdcd4e1545925206aa56b97ed521edfd356cfe3))

## [0.1.1] - 2026-08-12

> Note: checked against the `ontoserver-extras-0.1.0` tag by diffing the values keys, not assembled from commit
> messages, so nothing user-facing since that release is missing.

### Added

- Chart description corrected — it still advertised a PV template, which now lives in the
  `ontoserver` chart.

- `collector.podSecurityContext` and `collector.containerSecurityContext`. The collector pod is
  built by the OpenTelemetry Operator from the `OpenTelemetryCollector` CR, so these render as CR
  fields rather than pod-spec fields: `spec.podSecurityContext` and `spec.securityContext` — the
  latter being the *container* context despite the name. Both verified against the `v1beta1` CRD
  shipped with operator 0.156.0. `spec.containerSecurityContext`, the plausible spelling, is not a
  field on the CRD. How that fails depends on the client, and both were tested against a live
  operator: `kubectl apply` rejects it with a strict decoding error, while **Helm succeeds and the
  API server prunes the field** — the release reports `deployed` and the collector runs with no
  container security context at all. The Helm path is the one that matters here and it is silent, so
  a test asserts the chart never emits that spelling.
  Validated on a cluster: the Operator (0.131.0) applies both contexts verbatim to the collector
  pod it builds, and the collector starts and runs under `readOnlyRootFilesystem` with all
  capabilities dropped.

- Readiness and liveness probes on the `varnish` container (`varnish.probes.*`, on by default).
  Only the metrics exporter sidecar had one before, so the Service began routing to a pod whose
  `varnishd` was not yet accepting connections and every rolling update dropped requests.

  Both are `tcpSocket` on the http port rather than `httpGet`. An HTTP probe would be proxied to
  Ontoserver: backend traffic on every period, and — worse — the cache marked unready whenever the
  backend was down, turning a backend outage into a cache outage and defeating the point of
  `varnish.graceSeconds`. The liveness probe is deliberately more tolerant than the readiness probe
  because a restart discards the whole cache.

  Note this is the one change here that is *not* pod-spec-neutral: the first upgrade rolls the
  Varnish Deployment once and the cache starts cold. Set `varnish.probes.enabled: false` to keep
  the previous behaviour.
- `collector.batch.sendBatchSize` and `collector.batch.timeout`, previously hardcoded.

- Opt-in security context: `varnish.podSecurityContext`, `varnish.containerSecurityContext` and
  `varnish.automountServiceAccountToken`. All default to unset, so upgrading an existing release
  leaves the pod spec byte-identical and does not discard a warm cache. The container-level value
  applies to every container in the pod — varnish, the metrics exporter and both trace sidecars —
  because they share a process namespace and are not independently isolatable.

### Fixed

- Traces now actually ship. The batch processor was configured with `timeout: 0s`, which does not
  mean "flush immediately" — it disables the flush timer, so spans were held until
  `send_batch_size` (1000) accumulated. A terminology server is usually quiet, so the practical
  effect was that tracing appeared configured and nothing arrived. Now defaults to `5s`, and a zero
  value is rejected at render time in any unit.
- The `filter/health_checks` processor now runs with `error_mode: ignore`. Its default,
  `propagate`, fails the entire batch when one condition errors, so a single span missing
  `http.url` would discard every span batched with it. The three `cache_lookup` conditions were
  also missing the nil guard the surrounding conditions already had — and a condition that errors
  is one that never matches, so the spans it should have filtered were being exported.

- Varnish now restarts when its VCL changes. `varnishd` parses `/etc/varnish/default.vcl` once
  at startup and never re-reads the mounted ConfigMap, so a `helm upgrade` that changed only a
  cache setting updated the ConfigMap, left the pod template untouched, and Varnish went on
  serving the previous VCL indefinitely. The Deployment pod template now carries a
  `checksum/config` annotation over the rendered VCL. Note this means upgrading to this version
  restarts Varnish once, discarding the warm cache.

### Changed

- The VCL body moved from `varnish-configmap.yaml` into a named template
  (`ontoserver-extras.varnish.vcl`) so the Deployment can hash exactly the VCL text. The
  rendered ConfigMap content is unchanged. The hash is deliberately independent of the chart
  version, so future releases do not restart Varnish without a VCL change.
- Chart icon URL now points at the `master` branch rather than the non-existent `main`.

## [0.1.0]

### Added

- Initial public release of the `ontoserver-extras` chart.
- Optional Varnish caching proxy support for Ontoserver deployments.
- Optional Prometheus metrics exporter support for Varnish.
- Optional OpenTelemetry tracing sidecars for Varnish.
- Optional OpenTelemetry Collector deployment support.
- Guidance for deploying alongside the main `ontoserver` chart with ArgoCD multi-source applications or plain Helm.
- Support for dedicated `$closure` backend routing when Varnish fronts a scaled Ontoserver deployment.

### Changed

- This initial `ontoserver-extras` release was created when the repository was tagged for the released `ontoserver` `0.2.0` chart.
