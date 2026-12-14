{{- define "mail-catcher.labels" -}}
app.kubernetes.io/name: mailpit
app.kubernetes.io/part-of: nextcloud-platform
app.kubernetes.io/component: demo-mail-catcher
{{- end -}}

{{- define "mail-catcher.selectorLabels" -}}
app.kubernetes.io/name: mailpit
app.kubernetes.io/component: demo-mail-catcher
{{- end -}}
