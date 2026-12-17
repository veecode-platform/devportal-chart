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

{{/*
Title of the RBAC sidebar item. The sidebar skips an item without a title, and the RBAC page answers 404 while
permissions are off. Empty only when the chart can tell that they are off: a PERMISSION_ENABLED in extraEnv or a
configuration file other than veecode-auth may turn them on, and then the item stays.
*/}}
{{- define "veecode.rbacMenuTitle" -}}
{{- $permission := (.Values.appConfig | default dict).permission | default dict -}}
{{- $hide := has (toString $permission.enabled) (list "false" "<nil>" "") -}}
{{- range .Values.extraEnv }}{{ if eq (toString .name) "PERMISSION_ENABLED" }}{{ $hide = false }}{{ end }}{{ end -}}
{{- range .Values.extraAppConfig }}{{ if ne (toString .configMapRef) "veecode-auth" }}{{ $hide = false }}{{ end }}{{ end -}}
{{- if not $hide }}RBAC{{ end -}}
{{- end -}}
