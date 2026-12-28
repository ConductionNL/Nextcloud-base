### Toegevoegd, 2026-12-28 (gedeelde Collabora-server voor demo-tenants)

`tenant.components.documentServer.mode: shared`: demo-tenants gebruiken één
gedeelde Collabora Online-server in plaats van elk een eigen.

- Nieuwe Application `argo/apps/platform-demo-office.yaml`: de chart
  `charts/tenant-document-server` in namespace `platform-demo`, host
  `office.demo.commonground.nu`.
- Geen gedeelde sleutel: de server vertrouwt alleen de Nextclouds in
  `wopiHosts` (Collabora alias groups); elke Nextcloud laat alleen de adressen
  in `wopi_allowlist` zijn WOPI-endpoints aanroepen. De suite eist dat
  `wopiHosts` precies de tenants met `mode: shared` noemt.
- Een shared tenant krijgt alleen de ConfigMap `richdocuments-wopi`;
  `nextcloud-tenants` wijst hem naar de demo-server.
- Validator: `mode` kent `shared`; `host`, `imageTag` en `resources` worden
  daarbij geweigerd.
- `docs/DOCUMENT-SERVER.md` noemt wat een demo-tenant aan isolatie inlevert.

Platformwijziging (nieuwe Application in `argo/`): mergen ma tot do na 17:00,
daarna `nextcloud-platform-bootstrap` handmatig syncen. Niet op een cluster
gedraaid.
