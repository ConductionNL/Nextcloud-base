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
{{- if and $ds.tenantConfig (not (regexMatch "^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z]{2,}$" (toString $ds.nextcloudHost))) -}}
{{- fail (printf "documentServer.nextcloudHost %q is geen hostnaam: de ApplicationSet hoort de publieke host van de Nextcloud te zetten, anders blijft het WOPI-pad open." (toString $ds.nextcloudHost)) -}}
{{- end -}}
{{- if not (regexMatch "^[0-9]+([.][0-9]+){4}@sha256:[0-9a-f]{64}$" (toString $ds.image.tag)) -}}
{{- fail (printf "documentServer.image.tag %q is geen vaste versie met digest, zoals 26.04.7.1.1@sha256:<64 hex>." (toString $ds.image.tag)) -}}
{{- end -}}
{{- if ne (toString $ds.ingress.className) "nginx" -}}
{{- fail (printf "documentServer.ingress.className %q: alleen nginx. De WOPI-Ingress zet het publieke WOPI-pad dicht met een Service zonder endpoints, en alleen ingress-nginx antwoordt dan 503; Traefik slaat zo'n backend over en laat het pad open. De Collabora-Ingress gebruikt annotaties van ingress-nginx. Eerst een geteste deny voor de andere controller." (toString $ds.ingress.className)) -}}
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
De CIDR's van wopiAllowlist. De ApplicationSet zet ze uit de annotatie
nextcloud.platform/pod-cidrs; ontbreekt die, dan is de lijst leeg en rendert
er niets. Elke entry: een IPv4-CIDR zonder witruimte, octetten 0 tot en met
255, geen voorloopnul in een octet of de prefix (010 leest een parser soms als
octaal), eerste octet niet 0, prefix /8 tot en met /32. De hook in
values/common.yaml toetst hetzelfde.
*/}}
{{- define "document-server.allowlistGuard" -}}
{{- if not .Values.wopiAllowlist.cidrs -}}
{{- fail "wopiAllowlist.cidrs is leeg: Nextcloud moet weten vanaf welke adressen Collabora zijn WOPI-endpoints aanroept. De ApplicationSet leest ze uit de annotatie nextcloud.platform/pod-cidrs op Argo's cluster-Secret voor in-cluster (docs/DOCUMENT-SERVER.md). Er wordt niets gerenderd." -}}
{{- end -}}
{{- range .Values.wopiAllowlist.cidrs -}}
{{- $c := toString . -}}
{{- if not (regexMatch "^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])[.]){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])/(0|[1-9][0-9]?)$" $c) -}}
{{- fail (printf "wopiAllowlist.cidrs bevat %q; verwacht een IPv4-CIDR zonder witruimte, elk octet 0 tot en met 255, zonder voorloopnul in een octet of de prefix, zoals 192.0.2.0/24." $c) -}}
{{- end -}}
{{- $parts := splitList "/" $c -}}
{{- $octets := splitList "." (first $parts) -}}
{{- $prefix := atoi (last $parts) -}}
{{- if or (lt $prefix 8) (gt $prefix 32) -}}
{{- fail (printf "wopiAllowlist.cidrs bevat %q: de prefix moet /8 tot en met /32 zijn; korter is (bijna) elk adres, niet het pod-netwerk." $c) -}}
{{- end -}}
{{- if eq (atoi (first $octets)) 0 -}}
{{- fail (printf "wopiAllowlist.cidrs bevat %q: een adres dat met 0 begint is geen pod-netwerk." $c) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Eén alias group per Nextcloud: eerst het interne adres waarlangs Collabora
terugbelt (WOPISrc, wopi_callback_url), dan de publieke host als alias. Geen
regex-escapes: gemeten op 26.04.7.1.1 escapet coolwsd de punten van een
gewone hostnaam zelf en vergelijkt hij letterlijk, en een alias met \. erin
leest hij niet meer als host en poort (docs/DOCUMENT-SERVER.md, "Gemeten").
*/}}
{{- define "document-server.aliasGroup" -}}
{{- printf "http://nextcloud.%s.svc.cluster.local:8080,https://%s:443" .namespace .host -}}
{{- end -}}

{{/*
Labels. De gedeelde demo-server (tenantConfig: false) is geen tenant en
krijgt daarom geen tenant-label; de component-label staat overal.
*/}}
{{- define "document-server.labels" -}}
app.kubernetes.io/name: document-server
app.kubernetes.io/part-of: nextcloud-platform
nextcloud.platform/component: document-server
{{- if .Values.documentServer.tenantConfig }}
nextcloud.platform/tenant: {{ .Values.tenant.name | quote }}
{{- end }}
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
