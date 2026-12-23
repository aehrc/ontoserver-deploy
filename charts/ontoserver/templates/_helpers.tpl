{{/*
Common labels applied to the metadata of every resource this chart creates.

These are metadata-only. They are deliberately NOT added to any selector:
  - Deployment/StatefulSet .spec.selector is immutable, so changing it breaks helm upgrade
    on an existing release.
  - StatefulSet .spec.volumeClaimTemplates is likewise immutable.
Use ontoserver.selectorLabels for anything that participates in matching.
*/}}
{{- define "ontoserver.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: ontoserver
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version | replace "+" "_" }}
{{- end }}

{{/*
Selector labels — the immutable identity of the Ontoserver pods.

This value is baked into the .spec.selector of existing Deployments and StatefulSets, so it
must never change. Everything that selects Ontoserver pods (Services, PodDisruptionBudget)
uses this and only this.
*/}}
{{- define "ontoserver.selectorLabels" -}}
app: {{ .Release.Name }}-ontoserver
{{- end }}

{{/*
Config checksum annotations for the Ontoserver pod template.

Without these, `helm upgrade` that changes only a secret value updates the Secret object and
leaves the pod template byte-identical, so no rollout happens and the running pods keep the
old value indefinitely. Ontoserver reads all of this configuration as environment variables,
which are resolved once at container start — unlike a mounted file, a Secret update is never
picked up by a running pod.

These hash the *values*, not the rendered manifests that the Helm documentation's canonical
pattern uses. Hashing the rendered Secret would fold in the common labels, which carry
helm.sh/chart: ontoserver-<version> — so every chart version bump would roll every pod even
with byte-identical configuration. An Ontoserver restart is expensive (the Lucene index is
re-opened on start), so that trade is not worth making here. Nothing is lost by hashing values
instead: secret.yaml is a straight passthrough of secretConfig, and the one other thing its
template controls — the Secret's name — already appears in the pod template's secretKeyRef,
so a rename rolls the pods on its own.

Deliberately NOT covered:
  - ontoserver.config — rendered directly as env values in the pod template, so a change
    already alters the template hash and rolls the pods without help.
  - ontoserver.existingSecretConfig — a Secret this chart does not own or read. Its content is
    invisible to the template, so rotating it requires an explicit `kubectl rollout restart`.
  - the image pull secrets — consumed only when the kubelet pulls an image. Rolling every pod
    because a registry credential rotated would be disruptive for no benefit; the pods already
    have their image.
  - ontoserver.customization — a user-supplied ConfigMap name, mounted as a volume. Kubelet
    syncs mounted ConfigMap updates in place, and the content is not visible here either.
*/}}
{{- define "ontoserver.configChecksums" -}}
{{- if gt (len .Values.ontoserver.secretConfig) 0 }}
checksum/secret-config: {{ .Values.ontoserver.secretConfig | toYaml | sha256sum }}
{{- end }}
{{- if .Values.ontoserver.externalSecret.enabled }}
{{- /* Only the parts that decide which env vars exist. refreshInterval is excluded (it changes
     no key), and so is externalSecret.imagePullSecret, per the pull-secret note above. Note
     this covers the ExternalSecret *spec*: when the upstream store rotates a value, External
     Secrets rewrites the target Secret and nothing here changes, so that case still needs a
     manual restart — or a reloader. */}}
checksum/external-secret: {{ dict "data" .Values.ontoserver.externalSecret.data "dataFrom" .Values.ontoserver.externalSecret.dataFrom "secretStoreRef" .Values.ontoserver.externalSecret.secretStoreRef | toYaml | sha256sum }}
{{- end }}
{{- end }}

{{/*
Pod-level security settings for the Ontoserver pod template.

Emitted by both deployment.yaml and statefulset.yaml, which must stay identical here — a
setting that applied to only one kind would be a trap for anyone switching between them.

Everything is opt-in and defaults to unset, so an upgrade of an existing release produces a
byte-identical pod spec and does not roll any pods. That is deliberate: the charts have run
without a securityContext since they were written, and imposing one by default would break
releases in ways this chart cannot predict — the Ontoserver image's uid, whether the
persistent volume's existing files are readable under a new fsGroup, and whether the mounted
customization ConfigMap is still readable are all deployment-specific. See the README for a
hardened configuration that has been verified against the images this chart ships.

automountServiceAccountToken is a tri-state, so `with` is wrong: it treats an explicit false
as absent and would silently drop the setting that actually matters. Only a nil value means
"leave it to the cluster default".
*/}}
{{- define "ontoserver.podSecurity" -}}
{{- with .Values.ontoserver.deployment.podSecurityContext }}
securityContext:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- if not (kindIs "invalid" .Values.ontoserver.deployment.automountServiceAccountToken) }}
automountServiceAccountToken: {{ .Values.ontoserver.deployment.automountServiceAccountToken }}
{{- end }}
{{- end }}

{{/*
Security context for the chart's `helm test` hook pods.

Unlike the workload pods, these are hardened unconditionally rather than opt-in. They are
chart-owned, ephemeral (they exist only for the duration of a `helm test`) and run nothing but
curl against a mounted script, so there is no existing release whose behaviour could change and
nothing deployment-specific to get wrong.

Doing this is not cosmetic. Cluster policy that audits pod security counts these pods too: on a
cluster with the AKS "allowed users and groups" policy, a release with a fully hardened workload
still reported violations from the test hooks alone, because the policy inspects the manifest and
does not care that curlimages/curl happens to default to a non-root uid.

uid 100 / gid 101 are curl_user / curl_group in curlimages/curl. readOnlyRootFilesystem is safe
only because every test script writes its response bodies to /tmp and each Job mounts an emptyDir
there — keep those together if either is changed.
*/}}
{{- define "ontoserver.testPodSecurity" -}}
automountServiceAccountToken: false
securityContext:
  runAsNonRoot: true
  runAsUser: 100
  runAsGroup: 101
  seccompProfile:
    type: RuntimeDefault
{{- end }}

{{- define "ontoserver.testContainerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop:
      - ALL
{{- end }}

{{/*
Is a PodDisruptionBudget field set?

`empty` cannot be used here: empty 0 is true, so it conflates a deliberate 0 with an unset
field and the caller then reports "set one of them" for a field that was set. Nil and the
empty string are unset; 0 is set (and rejected separately, with a reason).
*/}}
{{- define "ontoserver.pdbIsSet" -}}
{{- if kindIs "invalid" . }}{{- else if eq (toString .) "" }}{{- else }}true{{- end }}
{{- end }}

{{/*
Render a PodDisruptionBudget field as a Kubernetes IntOrString.

Percentages must be quoted strings ("25%") and counts must stay unquoted integers. Quoting
everything would emit minAvailable: "1", which the API server tries to parse as a percentage
and rejects; quoting nothing would emit an unquoted 25% that survives YAML parsing but is
fragile. So quote if and only if the value is a percentage.
*/}}
{{- define "ontoserver.pdbValue" -}}
{{- if hasSuffix "%" (toString .) }}{{ toString . | quote }}{{ else }}{{ . }}{{ end }}
{{- end }}

{{/*
The effective Deployment update strategy.

`RollingUpdate` cannot work for a Deployment that mounts a ReadWriteOnce volume. The strategy
brings up the replacement pod before tearing the old one down, but a RWO disk can only be
attached to one node at a time, so if the replacement lands on a different node it waits forever:

    Warning  FailedAttachVolume  Multi-Attach error for volume "pvc-..."
             Volume is already used by pod(s) <old pod>

The old pod is never torn down, so the rollout never completes without manual intervention. This
was reproduced on a live cluster, and it also blocks PVC expansion — a resize sits in `Resizing`
until the volume detaches. So `Recreate` is substituted rather than merely recommended: the
requested strategy is not slower or riskier here, it is unachievable.

Deliberately scoped to RWO/ReadWriteOncePod. `ReadWriteMany` (Azure Files, NFS) can be attached
to several nodes at once and rolls without incident, so those users keep zero-downtime upgrades.
StatefulSets are unaffected — each pod gets its own PVC via volumeClaimTemplates and the ordered
strategy never overlaps two pods on one volume.
*/}}
{{- define "ontoserver.deploymentStrategy" -}}
{{- $p := .Values.ontoserver.deployment.persistence -}}
{{- $exclusive := list "ReadWriteOnce" "ReadWriteOncePod" -}}
{{- $filesExclusive := and $p.enabledForDeployment (has $p.files.accessMode $exclusive) -}}
{{- $dbExclusive := and $p.enabledForDeployment (eq $p.mode "split") .Values.ontoserver.deployment.db.enabled (has $p.dbfiles.accessMode $exclusive) -}}
{{- if or $filesExclusive $dbExclusive -}}
Recreate
{{- else -}}
{{ required "ontoserver.deployment.deploymentStrategy is required" .Values.ontoserver.deployment.deploymentStrategy }}
{{- end -}}
{{- end }}

{{/*
Global rules for the cost-based rate limit (envoygateway.costRateLimit), as a YAML list, or
nothing when every budget is 0. Every rule counts only requests the Lua script marks
x-ontoserver-ratelimit: limited. The per-IP minute rule charges the estimate on arrival and the
rest ("topup") when the response starts, so a client cannot start many costly requests at once.
The estimate is never refunded, because the counters only grow, so a fast answer still costs its
whole estimate; that is right for a burst, but would wrongly add up over an hour. The other rules
(per-IP hour, per tool, whole server) therefore charge only the served time. That also means a
refused request does not drain the shared rules, so a client retrying after 429 blocks only itself.

The per-IP rules count "limited" and "priority" requests; the shared rules count only "limited".
So users of a browser app in priorityOrigins keep their own per-IP budgets when other
clients have used up the per-tool or whole-server budgets.

The per-IP hour rule is split over two CIDR halves because Envoy Gateway gives two rules with the
same client selectors one counter, which would merge the minute and hour budgets.

Two optional sets of rules follow, each with its own shadowMode. They match the x-ontoserver-strain
header, "<state>-<group>", which also keeps their counters apart from the rules above:
- heavyCalls: a per-IP minute budget for the operations it lists, counted at all times.
- strain: per-IP and per-tool budgets that count only while the server is strained, and never
  count the cheap group. There are no whole-server ones: they would refuse light users too.
*/}}
{{- define "ontoserver.costRateLimitRules" -}}
{{- $cost := .Values.envoygateway.costRateLimit -}}
{{- $b := $cost.budgetsMs -}}
{{- $limited := dict "headers" (list (dict "name" "x-ontoserver-ratelimit" "type" "Exact" "value" "limited")) -}}
{{- $client := dict "headers" (list (dict "name" "x-ontoserver-ratelimit" "type" "RegularExpression" "value" "^(limited|priority)$")) -}}
{{- $ns := "ontoserver.ratelimit" -}}
{{- $clientCost := dict "request" (dict "from" "Metadata" "metadata" (dict "namespace" $ns "key" "estimate")) "response" (dict "from" "Metadata" "metadata" (dict "namespace" $ns "key" "topup")) -}}
{{- $servedCost := dict "request" (dict "from" "Number" "number" 0) "response" (dict "from" "Metadata" "metadata" (dict "namespace" $ns "key" "served")) -}}
{{- $ip := dict "sourceCIDR" (dict "type" "Distinct" "value" "0.0.0.0/0") -}}
{{- $ipLow := dict "sourceCIDR" (dict "type" "Distinct" "value" "0.0.0.0/1") -}}
{{- $ipHigh := dict "sourceCIDR" (dict "type" "Distinct" "value" "128.0.0.0/1") -}}
{{- $tool := dict "headers" (list (dict "name" "x-ontoserver-tool" "type" "Distinct")) -}}
{{- $shadow := $cost.shadowMode -}}
{{- $specs := list
  (list $b.perIpMinute "Minute" (list $client $ip) $clientCost $shadow)
  (list $b.perIpHour "Hour" (list $client $ipLow) $servedCost $shadow)
  (list $b.perIpHour "Hour" (list $client $ipHigh) $servedCost $shadow)
  (list $b.perToolHour "Hour" (list $limited $tool) $servedCost $shadow)
  (list $b.serverMinute "Minute" (list $limited) $servedCost $shadow)
  (list $b.serverHour "Hour" (list $limited) $servedCost $shadow) -}}
{{- $heavy := $cost.heavyCalls -}}
{{- if $heavy.enabled -}}
{{- $header := dict "name" "x-ontoserver-strain" "type" "RegularExpression" "value" "^(normal|strained)-heavy$" -}}
{{- $specs = append $specs (list $heavy.perIpMinute "Minute" (list (dict "headers" (append $client.headers $header)) $ip) $clientCost $heavy.shadowMode) -}}
{{- end -}}
{{- $strain := $cost.strain -}}
{{- if $strain.enabled -}}
{{- $sb := $strain.budgetsMs -}}
{{- $header := dict "name" "x-ontoserver-strain" "type" "RegularExpression" "value" "^strained-(budget|heavy)$" -}}
{{- $heavyHeader := dict "name" "x-ontoserver-strain" "type" "Exact" "value" "strained-heavy" -}}
{{- $sClient := dict "headers" (append $client.headers $header) -}}
{{- $sLimited := dict "headers" (append $limited.headers $header) -}}
{{- $sHeavy := dict "headers" (append $client.headers $heavyHeader) -}}
{{- $specs = concat $specs (list
  (list $sb.perIpMinute "Minute" (list $sClient $ip) $clientCost $strain.shadowMode)
  (list $sb.perIpHour "Hour" (list $sClient $ipLow) $servedCost $strain.shadowMode)
  (list $sb.perIpHour "Hour" (list $sClient $ipHigh) $servedCost $strain.shadowMode)
  (list $sb.perToolHour "Hour" (list $sLimited $tool) $servedCost $strain.shadowMode)
  (list $sb.heavyPerIpMinute "Minute" (list $sHeavy $ip) $clientCost $strain.shadowMode)) -}}
{{- end -}}
{{- $rules := list -}}
{{- range $specs -}}
{{- $requests := int64 (index . 0) -}}
{{- if gt $requests 0 -}}
{{- $rule := dict "clientSelectors" (index . 2) "limit" (dict "requests" $requests "unit" (index . 1)) "cost" (index . 3) -}}
{{- if index . 4 -}}
{{- $_ := set $rule "shadowMode" true -}}
{{- end -}}
{{- $rules = append $rules $rule -}}
{{- end -}}
{{- end -}}
{{- if $rules -}}
{{- toYaml $rules -}}
{{- end -}}
{{- end -}}

{{/*
A Kubernetes CPU quantity ("1500m", "6", 0.5) in cores.
*/}}
{{- define "ontoserver.cpuCores" -}}
{{- $cpu := toString . -}}
{{- if hasSuffix "m" $cpu -}}
{{- divf (trimSuffix "m" $cpu | float64) 1000.0 -}}
{{- else -}}
{{- $cpu -}}
{{- end -}}
{{- end -}}

{{/*
The Prometheus query of the strain switch: above 0 means strained. Unless strain.query replaces
it, that is any Ontoserver pod over cpuThreshold of its CPU limit, or with pendingConnections
requests waiting for a database connection, at any moment in the last holdSeconds. "or" with a
label keeps the switch working when one of the two metrics is missing.
*/}}
{{- define "ontoserver.strainQuery" -}}
{{- $strain := .Values.envoygateway.costRateLimit.strain -}}
{{- if $strain.query -}}
{{- $strain.query -}}
{{- else -}}
{{- $cores := include "ontoserver.cpuCores" .Values.ontoserver.resources.ontoserver.limits.cpu -}}
{{- $cpu := printf `max(sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="%s",container="%s-ontoserver"}[1m]))) / %s > bool %v` .Release.Namespace .Release.Name $cores $strain.cpuThreshold -}}
{{- $db := printf `max(hikaricp_connections_pending{namespace="%s",pod=~"%s-(ontoserver-deployment|statefulset)-.*"}) >= bool %v` .Release.Namespace .Release.Name $strain.pendingConnections -}}
{{- printf `max_over_time(max((%s) or label_replace(%s,"signal","db","",""))[%ds:10s])` $cpu $db (int64 $strain.holdSeconds) -}}
{{- end -}}
{{- end -}}

{{/*
Access log fields for the cost-based rate limit, without braces. ratelimit_limit and
ratelimit_remaining are the first x-ratelimit-* response headers, which the global rules set:
remaining "0" with a windowed limit ("...;w=60") marks a request the rules refused, or in shadow
mode would have refused.
*/}}
{{- define "ontoserver.costRateLimitLogFields" -}}
"client_ip":"%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%","ratelimit_class":"%REQ(X-ONTOSERVER-RATELIMIT)%","ratelimit_tool":"%REQ(X-ONTOSERVER-TOOL)%","ratelimit_strain":"%REQ(X-ONTOSERVER-STRAIN)%","ratelimit_limit":"%RESP(X-RATELIMIT-LIMIT)%","ratelimit_remaining":"%RESP(X-RATELIMIT-REMAINING)%","cost_estimate_ms":"%DYNAMIC_METADATA(ontoserver.ratelimit:estimate)%","cost_served_ms":"%DYNAMIC_METADATA(ontoserver.ratelimit:served)%","ratelimit_would_refuse":"%DYNAMIC_METADATA(ontoserver.ratelimit:would_refuse)%"
{{- end -}}
