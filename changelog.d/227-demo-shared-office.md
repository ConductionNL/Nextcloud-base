### Toegevoegd — 2026-12-28 (gedeelde Collabora-server voor demo-tenants)

`tenant.components.documentServer.mode: shared`: demo-tenants gebruiken één
gedeelde Collabora Online-server in plaats van elk een eigen.

- Nieuwe Application `argo/apps/demo-office.yaml` (`demo-office`): de chart
  `charts/tenant-document-server` in namespace `platform-demo`, host
  `office.demo.commonground.nu`, zonder namespace-label voor de
  NetworkPolicies van Redis en PgBouncer. De values staan in
  `charts/tenant-document-server/values-demo-office.yaml`, op `release`.
- Geen gedeelde sleutel: de server vertrouwt alleen de Nextclouds in
  `wopiHosts` (Collabora alias groups; leeg weigert hij elke WOPISrc,
  gemeten); elke Nextcloud laat alleen de adressen in `wopi_allowlist` zijn
  WOPI-endpoints aanroepen. De suite eist dat `wopiHosts` precies de tenants
  met `mode: shared` noemt.
- Een shared tenant krijgt alleen de ConfigMap `richdocuments-wopi` en de
  WOPI-Ingress; `nextcloud-tenants` wijst hem naar de demo-server.
- Validator: `mode` kent `shared`; `host`, `imageTag` en `resources` worden
  daarbij geweigerd, en `shared` alleen voor een tenant op `release` (niet
  wave 0, niet `environment: accept`), omdat `demo-office` zijn `wopiHosts`
  van `release` leest.
- `docs/DOCUMENT-SERVER.md` noemt wat een demo-tenant aan isolatie inlevert.

Platformwijziging (nieuwe Application in `argo/`): mergen ma tot do na 17:00.
Eerst promoveren naar `release`, dan `nextcloud-platform-bootstrap` handmatig
syncen. Een volgende demo-tenant is een `platform`-PR (tenantbestand plus een
regel in `values-demo-office.yaml`) zonder bootstrap-sync; elke wijziging van
`wopiHosts` herstart de gedeelde server. Niet op een cluster
gedraaid.
