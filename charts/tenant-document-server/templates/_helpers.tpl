{{/*
Weiger te renderen als de ApplicationSet iets niet heeft gezet. Wordt vanuit
elk template aangeroepen, zodat er nooit een halve set ontstaat.
*/}}
{{- define "document-server.guard" -}}
{{- if not .Values.tenant.name -}}
{{- fail "tenant.name is leeg: de ApplicationSet hoort hem te zetten." -}}
{{- end -}}
{{- if and .Values.documentServer.server (not .Values.documentServer.host) -}}
{{- fail "documentServer.host is leeg: de ApplicationSet hoort hem te zetten." -}}
{{- end -}}
{{- if not (has .Values.documentServer.jwt.source (list "generate" "shared")) -}}
{{- fail (printf "documentServer.jwt.source %q is onbekend; verwacht generate of shared." .Values.documentServer.jwt.source) -}}
{{- end -}}
{{- if not (regexMatch "^v[0-9]+[.][0-9]+[.][0-9]+$" (toString .Values.documentServer.image.tag)) -}}
{{- fail (printf "documentServer.image.tag %q is geen vaste versie zoals v9.3.8." (toString .Values.documentServer.image.tag)) -}}
{{- end -}}
{{- end -}}

{{- define "document-server.labels" -}}
app.kubernetes.io/name: document-server
app.kubernetes.io/part-of: nextcloud-platform
nextcloud.platform/tenant: {{ .Values.tenant.name | quote }}
{{- end -}}

{{- define "document-server.selectorLabels" -}}
app.kubernetes.io/name: document-server
app.kubernetes.io/instance: documentserver
{{- end -}}
