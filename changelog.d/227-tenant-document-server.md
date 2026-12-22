### Toegevoegd — 2026-12-14 (Nextcloud Office per tenant)

Nieuwe opt-in component `tenant.components.documentServer` met
`mode: dedicated`: een eigen Euro-Office document server (Nextcloud Office)
naast de tenant.

- Nieuwe chart `charts/tenant-document-server`: StatefulSet met drie PVC's,
  seed-initContainer, probes op `/healthcheck`, `preStop`
  `documentserver-prepare4shutdown.sh`, Service, Ingress op
  `office.<tenant-host>` met Let's Encrypt, JWT via ESO (`eurooffice-jwt`).
- Nieuwe ApplicationSet `nextcloud-tenant-document-server` met een
  post-selector op `enabled`, zoals `nextcloud-tenant-routes`.
- `nextcloud-tenants`: alleen voor zo'n tenant `eurooffice.config.php` (de drie
  URL's en de JWT uit een gemount bestand) en het interne trusted domain.
  Alle bestaande tenants renderen byte-gelijk.
- `validate-values.sh` controleert de sleutel; dertien nieuwe fixtures.
  Nieuwe suite `nextcloud-platform/tests/run-document-server-tests.sh`, gedraaid
  door `scripts/verify.sh`.
- Docs: `docs/DOCUMENT-SERVER.md`, sectie in `docs/ADDING-TENANT.md`.

Platformwijziging (ApplicationSet): mergen ma tot do na 17:00, daarna
`nextcloud-platform-bootstrap` handmatig syncen. Niet op een cluster gedraaid.
