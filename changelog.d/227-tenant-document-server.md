### Toegevoegd, 2026-12-28 (Nextcloud Office per tenant)

Nieuwe opt-in component `tenant.components.documentServer` met
`mode: dedicated`: een eigen Collabora Online-server (CODE, Nextcloud Office)
naast de tenant, met de app `richdocuments`.

- Nieuwe chart `charts/tenant-document-server`: Deployment `collabora`
  (`docker.io/collabora/code:26.04.7.1.1` op digest), zonder capabilities en
  als niet-root, probes op `/livez` en `/readyz`, Service op 9980, Ingress op
  `office.<tenant-host>` met Let's Encrypt, en de ConfigMap
  `richdocuments-wopi` met `wopi_allowlist`. Die allowlist
  (`wopiAllowlist.cidrs`) vult het platform per cluster in; leeg rendert niet.
- Nieuwe ApplicationSet `nextcloud-tenant-document-server` met een
  post-selector op `enabled`, zoals `nextcloud-tenant-routes`.
- `nextcloud-tenants`: alleen voor zo'n tenant vier env-vars voor de hook en
  het interne trusted domain. Alle bestaande tenants renderen byte-gelijk.
- Conduction-apps-hook (`values/common.yaml`): zet met
  `occ config:app:set richdocuments` `wopi_allowlist`, `wopi_url`,
  `public_wopi_url`, `wopi_callback_url` en
  `disable_certificate_verification=no`; alles of niets, in de state-sleutel.
  Tien nieuwe hook-tests.
- `validate-values.sh` controleert de sleutel (richdocuments verplicht,
  Nextcloud 31 t/m 35, image-tag met digest). Nieuwe suite
  `nextcloud-platform/tests/run-document-server-tests.sh`, gedraaid door
  `scripts/verify.sh`.
- Docs: `docs/DOCUMENT-SERVER.md` (met "Waarom zo"), sectie in
  `docs/ADDING-TENANT.md`.

Platformwijziging (ApplicationSet, hook in `values/common.yaml`): mergen ma tot
do na 17:00, daarna `nextcloud-platform-bootstrap` handmatig syncen. Niet op
een cluster gedraaid.
