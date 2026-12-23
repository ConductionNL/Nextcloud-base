{{/*
Weiger te renderen als de bevestiging of de namespace niet klopt. Elk template
roept dit aan, zodat er nooit een half gerenderde set ontstaat.
*/}}
{{- define "demo-rebuild.guard" -}}
{{- if not .Values.tenant.name -}}
{{- fail "tenant.name is leeg: de ApplicationSet hoort hem te zetten." -}}
{{- end -}}
{{- if ne .Values.demoRebuild.confirmWipe .Values.tenant.name -}}
{{- fail (printf "tenant.components.demoRebuild.confirmWipe moet letterlijk de tenantnaam zijn (%q), maar is %q. Deze component wist elke nacht de tenant; er wordt niets gerenderd." .Values.tenant.name .Values.demoRebuild.confirmWipe) -}}
{{- end -}}
{{- if ne .Release.Namespace .Values.tenant.name -}}
{{- fail (printf "De release staat in namespace %q, niet in die van tenant %q. Deze component wist alleen zijn eigen tenant; er wordt niets gerenderd." .Release.Namespace .Values.tenant.name) -}}
{{- end -}}
{{- end -}}

{{- define "demo-rebuild.labels" -}}
app.kubernetes.io/name: tenant-demo-rebuild
app.kubernetes.io/part-of: nextcloud-platform
nextcloud.platform/tenant: {{ .Values.tenant.name | quote }}
{{- end -}}
