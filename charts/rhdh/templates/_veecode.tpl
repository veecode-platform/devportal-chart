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

{{/*
Init container that records, for the notice of the plugin installer, the names of the environment variables and the
configuration keys of the portal container. The installer runs without them. It writes names, never values, to the
devportal-init volume. Same env, envFrom, configuration files and mounts as backstage-backend; the variables that the pod
template sets by itself go with a placeholder, because only their names are recorded. It never stops the pod: see
missing-variables.js in the image. An image without that script skips it.
*/}}
{{- define "veecode.portalEnvironment" -}}
{{- $installDir := "/opt/app-root/src" -}}
- name: record-portal-environment
  image: {{ include "rhdh.image" . }}
  imagePullPolicy: {{ .Values.image.pullPolicy | quote }}
  {{- with .Values.containerSecurityContext }}
  securityContext:
    {{- include "common.tplvalues.render" (dict "value" . "context" $) | nindent 4 }}
  {{- end }}
  command:
    - /bin/sh
    - -c
    - '[ ! -f missing-variables.js ] || node missing-variables.js record "$@" || true'
    - record
  args:
    {{- if .Values.argsOverride }}
    {{- range .Values.argsOverride }}
    - {{ . | quote }}
    {{- end }}
    {{- else }}
    - "--config"
    - "dynamic-plugins-root/app-config.dynamic-plugins.yaml"
    {{- if .Values.appConfig }}
    - "--config"
    - "{{ $installDir }}/app-config-from-configmap.yaml"
    {{- end }}
    {{- range .Values.extraAppConfig }}
    - "--config"
    - "{{ $installDir }}/{{ .filename }}"
    {{- end }}
    {{- range .Values.extraArgs }}
    - {{ . | quote }}
    {{- end }}
    {{- end }}
  resources:
    requests: {cpu: 50m, memory: 64Mi}
    limits: {cpu: 500m, memory: 256Mi}
  {{- if or .Values.envFromOverride .Values.extraEnvFrom }}
  envFrom:
    {{- include "common.tplvalues.render" (dict "value" (.Values.envFromOverride | default .Values.extraEnvFrom) "context" $) | nindent 4 }}
  {{- end }}
  env:
    {{- if .Values.envOverride }}
    {{- include "common.tplvalues.render" (dict "value" .Values.envOverride "context" $) | nindent 4 }}
    {{- else }}
    - {name: APP_CONFIG_backend_listen_port, value: "set by the chart"}
    {{- if .Values.auth.backend.enabled }}
    - {name: BACKEND_SECRET, value: "set by the chart"}
    {{- end }}
    {{- if or .Values.postgresql.enabled .Values.externalDatabase.host }}
    {{- range list "POSTGRES_HOST" "POSTGRES_PORT" "POSTGRES_USER" "POSTGRES_PASSWORD" }}
    - {name: {{ . }}, value: "set by the chart"}
    {{- end }}
    {{- end }}
    {{- with .Values.extraEnv }}
    {{- include "common.tplvalues.render" (dict "value" . "context" $) | nindent 4 }}
    {{- end }}
    {{- end }}
    - {name: DEVPORTAL_RECORD_DIR, value: /devportal-init}
  volumeMounts:
    - {name: devportal-init, mountPath: /devportal-init}
    {{- if .Values.appConfig }}
    - name: backstage-app-config
      mountPath: "{{ $installDir }}/app-config-from-configmap.yaml"
      subPath: app-config.yaml
    {{- end }}
    {{- range .Values.extraAppConfig }}
    - name: {{ .configMapRef }}
      mountPath: "{{ $installDir }}/{{ .filename }}"
      subPath: {{ .filename }}
    {{- end }}
    {{- with .Values.extraVolumeMounts }}
    {{- include "common.tplvalues.render" (dict "value" . "context" $) | nindent 4 }}
    {{- end }}
  workingDir: {{ $installDir }}
{{- end -}}

{{/*
Source of the PG_* variables of the plugin installer, which reads the Marketplace selections from the database before the
portal starts: the envFrom of the portal container. Every name gets a prefix that nothing reads, because the installer
obeys variables that are meant for the portal (HTTPS_PROXY, NODE_OPTIONS, SKIP_INTEGRITY_CHECK). The command in
dynamicPlugins.initContainer.commandOverride copies the five PG_* back.
*/}}
{{- define "veecode.installerEnvFrom" -}}
{{- with .Values.envFromOverride | default .Values.extraEnvFrom -}}
envFrom:
  {{- range include "common.tplvalues.render" (dict "value" . "context" $) | fromYamlArray }}
  - {{ merge (dict "prefix" (printf "PORTAL_ENV_%s" (.prefix | default ""))) . | toJson }}
  {{- end }}
{{- end }}
{{- end -}}

{{/*
Stops on values of the 1.x chart. Helm ignores keys that a chart does not know, so the portal would start without the
configuration of the customer: no sign-in, none of their plugins.
*/}}
{{- define "veecode.refuseOldValues" -}}
{{- $found := list -}}
{{- if not (kindIs "invalid" .Values.upstream) }}{{ $found = append $found (quote "upstream") }}{{ end -}}
{{- if not (kindIs "invalid" .Values.global.dynamic) }}{{ $found = append $found (quote "global.dynamic") }}{{ end -}}
{{- if $found -}}
{{- fail (printf "\n\nThe values have %s, from the devportal chart 1.x (DevPortal 3.x). Chart %s does not read these keys, and the portal would start without your configuration.\nConvert the values with the migration guide from 3.x to 4.x, remove these keys, and run helm again. With --reuse-values, pass the converted file with --reset-values instead.\n" (join " and " $found) .Chart.Version) -}}
{{- end -}}
{{- end -}}
