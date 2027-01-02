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
{{- if ne .Values.demoAllowlist.tenant .Values.tenant.name -}}
{{- fail (printf "Tenant %q staat niet op de lijst van demo-tenants (nextcloud-platform/values/demo-rebuild-tenants.yaml). Alleen het platform zet de nachtelijke herbouw aan; er wordt niets gerenderd." .Values.tenant.name) -}}
{{- end -}}
{{- if not .Values.apiServer.cidrs -}}
{{- fail "apiServer.cidrs is leeg: de egress van de Job mag alleen naar de Kubernetes API-server, en die adressen zijn per cluster. De ApplicationSet leest ze uit de annotatie nextcloud.platform/apiserver-cidrs op de cluster-Secret van Argo (docs/DEMO-REBUILD.md); ontbreekt die, dan wordt er niets gerenderd." -}}
{{- end -}}
{{- range .Values.apiServer.cidrs -}}
{{- /* Elk octet 0 tot en met 255, zonder voorloopnul (010 leest een parser soms als octaal). */ -}}
{{- if not (regexMatch "^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])/32$" (toString .)) -}}
{{- fail (printf "apiServer.cidrs bevat %q; verwacht één IPv4-adres als /32, elk octet 0 tot en met 255 zonder voorloopnul, zoals 192.0.2.1/32: de API-server en het ClusterIP van default/kubernetes zijn losse adressen." (toString .)) -}}
{{- end -}}
{{- if eq . "0.0.0.0/32" -}}
{{- fail "apiServer.cidrs bevat \"0.0.0.0/32\": dat is geen adres van de API-server." -}}
{{- end -}}
{{- end -}}
{{- if ne .Release.Namespace .Values.tenant.name -}}
{{- fail (printf "De release staat in namespace %q, niet in die van tenant %q. Deze component wist alleen zijn eigen tenant; er wordt niets gerenderd." .Release.Namespace .Values.tenant.name) -}}
{{- end -}}
{{- $m := include "demo-rebuild.startMinute" . | int -}}
{{- if gt $m (int .Values.job.maxStartMinute) -}}
{{- fail (printf "demoRebuild.schedule %q start om 02:%02d; de herbouw moet tussen 02:00 en 04:00 (Europe/Amsterdam) klaar zijn en mag daarom ten laatste om 02:%02d starten." .Values.demoRebuild.schedule $m (int .Values.job.maxStartMinute)) -}}
{{- end -}}
{{- if lt (include "demo-rebuild.nextcloudReadySeconds" . | int) (int .Values.job.minNextcloudReadySeconds) -}}
{{- fail "De wachttijd voor Nextcloud past niet binnen 02:00 tot 04:00; controleer job.* in values.yaml." -}}
{{- end -}}
{{- end -}}

{{/*
Startminuut M van een schema "M 2 * * *". Een ander uur of een minuutveld dat
geen enkel getal is, rendert niet: de herbouw hoort in 02:00 tot 04:00.
*/}}
{{- define "demo-rebuild.startMinute" -}}
{{- $f := splitList " " .Values.demoRebuild.schedule -}}
{{- if or (ne (len $f) 5) (not (regexMatch "^[0-9]{1,2}$" (index $f 0))) (ne (index $f 1) "2") -}}
{{- fail (printf "demoRebuild.schedule %q moet om 02:MM starten (vijf velden, minuut een getal, uur 2): demo-omgevingen worden herbouwd tussen 02:00 en 04:00 (Europe/Amsterdam)." .Values.demoRebuild.schedule) -}}
{{- end -}}
{{- index $f 0 | int -}}
{{- end -}}

{{/* activeDeadlineSeconds: einde uiterlijk 04:00, ook bij een late start. */}}
{{- define "demo-rebuild.deadlineSeconds" -}}
{{- sub (sub (int .Values.job.windowSeconds) (int .Values.job.startingDeadlineSeconds)) (mul 60 (include "demo-rebuild.startMinute" . | int)) -}}
{{- end -}}

{{/* Wat er binnen de deadline voor Nextcloud overblijft. */}}
{{- define "demo-rebuild.nextcloudReadySeconds" -}}
{{- sub (include "demo-rebuild.deadlineSeconds" . | int) (add (int .Values.job.goneTimeoutSeconds) (int .Values.job.postgresReadyTimeoutSeconds) (int .Values.job.marginSeconds)) -}}
{{- end -}}

{{- define "demo-rebuild.labels" -}}
app.kubernetes.io/name: tenant-demo-rebuild
app.kubernetes.io/part-of: nextcloud-platform
nextcloud.platform/tenant: {{ .Values.tenant.name | quote }}
{{- end -}}
