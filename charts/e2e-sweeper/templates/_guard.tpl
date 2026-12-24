{{- define "e2e-sweeper.guard" -}}
{{- if ne .Values.environment "non" -}}
{{- fail (printf "e2e-sweeper deletes users and runs in non only, not %q" .Values.environment) -}}
{{- end -}}
{{- end -}}
