{{/*
Weiger te renderen als de ApplicationSet iets niet heeft gezet. Wordt vanuit
elk template aangeroepen, zodat er nooit een halve set ontstaat.
*/}}
{{- define "document-server.guard" -}}
{{- $ds := .Values.documentServer -}}
{{- if not .Values.tenant.name -}}
{{- fail "tenant.name is leeg: de ApplicationSet hoort hem te zetten." -}}
{{- end -}}
{{- if and $ds.server (not $ds.host) -}}
{{- fail "documentServer.host is leeg: de ApplicationSet hoort hem te zetten." -}}
{{- end -}}
{{- if not (regexMatch "^[0-9]+([.][0-9]+){4}@sha256:[0-9a-f]{64}$" (toString $ds.image.tag)) -}}
{{- fail (printf "documentServer.image.tag %q is geen vaste versie met digest, zoals 26.04.7.1.1@sha256:<64 hex>." (toString $ds.image.tag)) -}}
{{- end -}}
{{- range $ds.wopiHosts -}}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$" (toString .namespace)) -}}
{{- fail (printf "documentServer.wopiHosts: namespace %q is geen geldige namespace." (toString .namespace)) -}}
{{- end -}}
{{- if not (regexMatch "^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z]{2,}$" (toString .host)) -}}
{{- fail (printf "documentServer.wopiHosts: host %q is geen geldige hostnaam." (toString .host)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
De CIDR's van wopiAllowlist, gecontroleerd zoals apiServer.cidrs in
charts/tenant-demo-rebuild: leeg, elk adres of geen IPv4-CIDR rendert niet.
*/}}
{{- define "document-server.allowlistGuard" -}}
{{- if not .Values.wopiAllowlist.cidrs -}}
{{- fail "wopiAllowlist.cidrs is leeg: Nextcloud moet weten vanaf welke adressen Collabora zijn WOPI-endpoints aanroept, en die adressen zijn per cluster (charts/tenant-document-server/values.yaml). Er wordt niets gerenderd." -}}
{{- end -}}
{{- range .Values.wopiAllowlist.cidrs -}}
{{- if not (regexMatch "^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$" (toString .)) -}}
{{- fail (printf "wopiAllowlist.cidrs bevat %q; verwacht een IPv4-CIDR zoals 100.96.0.0/11." (toString .)) -}}
{{- end -}}
{{- if or (hasSuffix "/0" (toString .)) (hasPrefix "0.0.0.0" (toString .)) -}}
{{- fail (printf "wopiAllowlist.cidrs bevat %q: dat is elk adres, niet het pod-netwerk." (toString .)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Eén alias group per Nextcloud: eerst het interne adres waarlangs Collabora
terugbelt (WOPISrc, wopi_callback_url), dan de publieke host als alias. Een
alias is een regex, dus de punten zijn geëscaped.
*/}}
{{- define "document-server.aliasGroup" -}}
{{- printf "http://nextcloud.%s.svc.cluster.local:8080,https://%s:443" .namespace (replace "." "\\." .host) -}}
{{- end -}}

{{- define "document-server.labels" -}}
app.kubernetes.io/name: document-server
app.kubernetes.io/part-of: nextcloud-platform
nextcloud.platform/tenant: {{ .Values.tenant.name | quote }}
{{- end -}}

{{- define "document-server.selectorLabels" -}}
app.kubernetes.io/name: document-server
app.kubernetes.io/instance: collabora
{{- end -}}

{{/* De publieke hosts van wopiHosts, als bronnen voor frame-ancestors. */}}
{{- define "document-server.frameAncestors" -}}
{{- $out := list -}}
{{- range .wopiHosts -}}
{{- $out = append $out (printf "https://%s" .host) -}}
{{- end -}}
{{- join " " $out -}}
{{- end -}}
