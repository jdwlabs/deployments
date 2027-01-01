{{/*
A PostSync hook Job running the api-gate suite against this environment, the
ExternalSecret holding the accounts it signs in with, and the alert on its
failure. Renders nothing unless e2eGate.enabled is true, and refuses any value that is
neither true nor false. Argo CD starts
PostSync hooks only once every resource of the sync is Healthy, so the Job
needs no rollout wait of its own.
*/}}
{{- define "e2e-gate.resources" -}}
{{- /* As text, because the string "false" is truthy to a template. */}}
{{- $enabled := toString (dig "enabled" false (.Values.e2eGate | default dict)) }}
{{- if not (has $enabled (list "true" "false")) }}
{{- fail (printf "e2eGate.enabled must be true or false, not %q" $enabled) }}
{{- end }}
{{- if eq $enabled "true" }}
{{- /* From the namespace, so an overlay cannot aim one environment at the other. */}}
{{- $environment := regexFind "(non|prd)$" .Release.Namespace }}
{{- if not $environment }}
{{- fail (printf "e2eGate: namespace %q names neither non nor prd" .Release.Namespace) }}
{{- end }}
{{- $name := printf "e2e-gate-%s" .Release.Name | trunc 63 | trimSuffix "-" }}
{{- /* prd signs in as its one synthetic user; an admin password never goes there. */}}
{{- $accounts := ternary (list "user") (list "user" "admin") (eq $environment "prd") }}
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: {{ $name }}
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: vault
  target:
    name: {{ $name }}
    creationPolicy: Owner
  data:
    {{- range $account := $accounts }}
    {{- range $field := list "username" "password" }}
    - secretKey: {{ $account }}_{{ $field }}
      remoteRef:
        key: jdwlabs/e2e/{{ $environment }}
        property: {{ $account }}_{{ $field }}
    {{- end }}
    {{- end }}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: {{ $name }}
  annotations:
    argocd.argoproj.io/hook: PostSync
    # Keeps the last run and its logs until the next sync replaces it.
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 600
  template:
    metadata:
      # Never the app's selector labels: its Service would send traffic here.
      labels:
        app.kubernetes.io/name: e2e-gate
        app.kubernetes.io/instance: {{ .Release.Name }}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: api-gate
          image: "{{ .Values.e2eGate.image.repository }}:{{ .Values.e2eGate.image.tag }}"
          securityContext:
            allowPrivilegeEscalation: false
            capabilities:
              drop: [ALL]
          env:
            - name: E2E_PROFILE
              value: {{ $environment }}-incluster
            {{- range $account := $accounts }}
            - name: E2E_{{ upper $account }}_EMAIL
              valueFrom:
                secretKeyRef:
                  name: {{ $name }}
                  key: {{ $account }}_username
            - name: E2E_{{ upper $account }}_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ $name }}
                  key: {{ $account }}_password
            {{- end }}
          resources:
            requests:
              cpu: 50m
              memory: 256Mi
            limits:
              # Three of these can run at once inside the namespace quota.
              cpu: 250m
              memory: 512Mi
---
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: {{ $name }}
  labels:
    tenant: jdwlabs
spec:
  groups:
    - name: {{ $name }}
      rules:
        - alert: E2EGateFailed
          # The Job condition, not its failed pods: a Job refused by quota never has one.
          expr: kube_job_failed{namespace="{{ .Release.Namespace }}", job_name="{{ $name }}", condition="true"} > 0
          labels:
            severity: {{ ternary "critical" "warning" (eq $environment "prd") }}
            tenant: jdwlabs
          annotations:
            summary: End-to-end check failed after syncing {{ .Release.Name }}
            description: Job {{ $name }} in {{ .Release.Namespace }} failed. Its pod log names the failing test.
            runbook_url: https://github.com/jdwlabs/deployments/blob/main/docs/e2e-gate.md
{{- end }}
{{- end }}
