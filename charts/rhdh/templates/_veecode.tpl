{{/*
DevPortal helpers. This file is ours: Red Hat's chart does not have it.
*/}}

{{/*
Content of app-config.veecode-auth.yaml, in the veecode-auth ConfigMap (extraDeploy in values.yaml).
The pod template hashes the same text (checksum/veecode-auth), so a change here restarts the pod.
The sign-in page only offers the guest with signInPage. A signInPage in appConfig is kept.
*/}}
{{- define "veecode.authConfig" -}}
{{- if .Values.global.veecode.guestAuth.enabled -}}
{{ .Files.Get "files/veecode/app-config.veecode-auth.yaml" }}
{{- if not (hasKey (.Values.appConfig | default dict) "signInPage") }}
signInPage: guest
{{- end }}
{{- else -}}
# global.veecode.guestAuth.enabled: false (default): no guest.
{}
{{- end }}
{{- end -}}
