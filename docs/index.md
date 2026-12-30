---
last_reviewed: 2026-12-23
owner: info@conduction.nl
---

# Documentatieoverzicht

Begin bij **`ARCHITECTURE.md`** voor het grote plaatje; duik daarna in het
hoofdstuk dat je nodig hebt.

> **Waar Argo van deployt:** **GitHub** (`origin`,
> `ConductionNL/Nextcloud-base`), sinds de terugmigratie van 2026-08-03. Een
> merge naar `main` deployt dus wél — en met `selfHeal` op 81 van de 82 apps
> gebeurt dat fleet-wide en meteen. Zie `ARCHITECTURE.md` §1-2.
>
> Kom je nog de oude regel tegen ("Argo reads Codeberg, never GitHub"), dan is
> die achterhaald.

## Hoofdstuk 0 - Het grote plaatje

- `ARCHITECTURE.md` - **start hier**: repos, GitOps-/secret-/auth-flows,
  namespace-conventie, bekende issues.

## Hoofdstuk 1 - Wat is dit platform?

- `../README.md` - korte platformintro + verwijzing naar deze docs
- `DATABASE.md` - databaseopties (MariaDB / in-cluster PG / external PG) en keuzes
- `CNPG-MIGRATIE.md` - afweging en plan voor consolidatie naar CloudNativePG.
  Bevat de meting die de kostenclaim onderuit haalt: **nog niet besloten**
- `SECRETS.md` - secretsbeheer: script-applied vs ESO (managed tenants)

## Hoofdstuk 2 - Tenants toevoegen of wijzigen

- `ADDING-TENANT.md` - tenant toevoegen (tenant-bestand, waarden, secrets).
  De WOO PWA-frontend van een tenant leeft in de repo `React-base`.
- `REMOVING-TENANT.md` - tenant veilig verwijderen (let op: namespace wordt
  **niet** automatisch opgeruimd — `preserveResourcesOnDeletion: true`)
- `CONFIG-CHANGES.md` - Nextcloud-config wijzigen via GitOps (env-var vs config.php)
- `CHECKS-AND-BALANCES.md` - PR-classificatie, labels, checks en gates
- `DOCUMENT-SERVER.md` - Nextcloud Office (Collabora Online) per tenant:
  `tenant.components.documentServer`

## Hoofdstuk 3 - Canary ring en rollouts

- `ROLLOUTS.md` - canary-ring model en promotieflow (`tenant.chartVersion`, `tenant.canary`)
- `UPGRADE.md` - upgradeprocedure en relatie met de canary-aanpak

## Hoofdstuk 4 - Operationele runbooks

- `GATEWAY-API.md` - een tenant naast zijn Ingress op de gedeelde Gateway zetten
  (migratie weg van ingress-nginx), en waarom dat nog niet vloot-breed kan
- `TENANT-OPERATIONS.md` - tenant reset, volledig verwijderen, opnieuw opzetten
- `DEMO-REBUILD.md` - een demo-tenant elke nacht opnieuw opbouwen uit git
  (`tenant.components.demoRebuild`): aanzetten, kosten, met de hand starten,
  falen, uitzetten
- `STORAGE-OPERATIONS.md` - PVC resizen, S3-databeheer
- `DEBUGGING.md` - database-shell/backup, logs, occ-status, one-liners
- `EMERGENCY.md` - noodprocedures (crashloops, sync-falen, storage vol,
  alles uitschakelen)

## Hoofdstuk 5 - Scripts

De scripts in `nextcloud-platform/scripts/`. `scripts/verify.sh` bewaakt dat
deze lijst compleet blijft.

| Script | Wat het doet |
|---|---|
| `validate-values.sh` | Valideert alle tenant-bestanden (vereiste velden, verboden velden, patronen) |
| `smoke-checks.sh` | Rendert de Helm-charts per tenant en valideert de manifests |
| `check-themes.sh` | Handmatige audit: toetst `themeClassname` aan conduction-theme én aan de CSS-bundle van een draaiend frontend-pod (geen CI-check, zie het script voor de reden) |
| `classify-change.sh` | Classificeert een commit-range als `platform`, `tenant-additive` of `mixed` (gebruikt door de promotie-workflow) |
| `check-tenant-params.sh` | Weigert in tenantbestanden top-level sleutels, merge keys en eigen tags die in een ApplicationSet-matrix een param van een ander kind kunnen overschrijven. `validate-values.sh` roept hem aan, en de promotie-workflows draaien hem vlak voor elke push naar `release` en `release-accept` op die commit (`--commit`). Tests: `nextcloud-platform/tests/run-tenant-params-tests.sh` |
| `collect-changelog.sh` | Voegt de per-PR changelog-fragmenten samen tot één sectie |
| `create-platform-secrets.sh` | Maakt het platform-secret `pgbouncer-credentials` aan |
| `create-postgres-admin-secret.sh` | Maakt het PostgreSQL-adminsecret dat de provisioning-Job gebruikt om tenant-databases en -users aan te maken |
| `create-tenant-secret.sh` | Maakt `nextcloud-secrets` voor één tenant (`--postgres` of MariaDB) |
| `cutover-tenant.sh` | Patcht `trusted_domains` en `overwrite.cli.url` in de live pod na het weghalen van een `tenant.hostname`-migratieoverride |
| `argocd-sync.sh` | Forceert een hard refresh + sync voor één of meer Argo Applications |
| `install-dev-tools.sh` | Installeert lokale tooling (yamllint, kubeconform, kube-score, conftest, gitleaks) |

Verwijderen doe je niet met een script uit deze repo, maar met
`openwoo-app-config/scripts/cleanup-tenant.sh` — zie `REMOVING-TENANT.md`.

### Tests

`nextcloud-platform/tests/run-tests.sh` houdt elke check in
`validate-values.sh` aan een goed- én een foutgeval (`tests/cases/`, per case
een `.yaml` met precies één afwijking en een `.expect` met `PASS` of de
vereiste deelstrings). `scripts/verify.sh` draait de suite mee.

Dat de validator over de echte vloot groen is, zegt alleen dat de huidige
bestanden schoon zijn — niet dat een check nog aanslaat op een fout die niemand
meer maakt. Een nieuwe check hoort dus met minstens twee cases te komen.

`nextcloud-platform/tests/run-hook-tests.sh` draait de Conduction-apps
install-hook uit `values/common.yaml` lokaal, met stubs voor `occ`, `curl` en
`chown`. Pariteitscases vergelijken hem met de bevroren oude hook
(`tests/hook-fixtures/legacy-before-starting.sh`); de overige cases dekken
generieke pins, checksum, mapnaam, links in de tarball, info.xml-id, falen dat
de vorige versie laat staan of terugzet, en een afgebroken wissel.
`scripts/verify.sh` draait ook deze suite mee.

`nextcloud-platform/tests/run-demo-rebuild-tests.sh` rendert
`charts/tenant-demo-rebuild` en het values-blok van de ApplicationSet
`nextcloud-tenant-demo-rebuild`, toetst `classify-change.sh` voor het blok, en
draait het herbouwscript tegen een nep-kubectl die PVC's pas laat verdwijnen
als hun pod weg is. De cases dekken een normale run, Argo dat replica's direct
terugzet, een Postgres-pod zonder PVC, elke controle die stopt voor het wissen,
SIGTERM voor en na het wissen, en de wachttijden. `scripts/verify.sh` draait
ook deze suite mee.

Een case kan een map `tests/cases/<naam>.fleet/` met andere tenantbestanden
meekrijgen, voor checks over tenants heen (bv. botsende hosts); zonder die map
is de vloot van de case leeg, zodat geen case van een echte tenant afhangt.

`nextcloud-platform/tests/manual/measure-collabora.sh` herhaalt met Docker de
metingen aan Collabora uit `docs/DOCUMENT-SERVER.md` ("Gemeten"). Met de hand,
na een nieuwe image-tag; niet in CI.

## Conventies (gelden overal)

- **Namespace = kale tenant-naam** (bv. `straatje-accept`). De Argo-*applicatie*
  heet `nc-<tenant>`, maar de namespace is de kale naam — niet `nc-<tenant>`.
- **Chart-versie** staat in de ApplicationSet (`targetRevision`, default `8.9.0`)
  en per-tenant via `tenant.chartVersion` — niet in `values/common.yaml`.

## Labels (PR governance)

Elke PR moet exact één passend label hebben (in GitHub; CI-governance én
deploy leven daar):

- `change/tenant-additive` - alleen tenant-bestanden
- `change/platform` - platform/mixed wijzigingen
