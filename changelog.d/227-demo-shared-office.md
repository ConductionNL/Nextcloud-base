### Toegevoegd — 2026-12-14 (gedeelde document server voor demo-tenants)

`tenant.components.documentServer.mode: shared`: demo-tenants gebruiken één
gedeelde Euro-Office document server in plaats van elk een eigen.

- Nieuwe Application `argo/apps/platform-demo-office.yaml`: de chart
  `charts/tenant-document-server` in namespace `platform-demo`, host
  `office.demo.commonground.nu`, 8 GB.
- De chart kan zonder server (`server: false`) en kopieert dan de gedeelde
  JWT-sleutel `office-demo-jwt` uit `nextcloud-platform`
  (`jwt.source: shared`). De demo-Application maakt die bron aan
  (`jwt.generateSharedSource`).
- `nextcloud-tenants` wijst een shared tenant naar de demo-server.
- Validator: `mode` kent nu `shared`; `host`, `imageTag`, `resources` en
  `storage` worden daarbij geweigerd. Drie nieuwe fixtures, vijf nieuwe
  tests.
- `docs/DOCUMENT-SERVER.md` noemt wat een demo-tenant aan isolatie inlevert.

Platformwijziging (nieuwe Application in `argo/`): mergen ma tot do na 17:00,
daarna `nextcloud-platform-bootstrap` handmatig syncen. Niet op een cluster
gedraaid.
