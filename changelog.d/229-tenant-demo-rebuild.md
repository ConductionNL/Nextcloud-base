### Toegevoegd — 2026-12-23 (nachtelijke herbouw van een demo-tenant, uit tenzij aangezet)

Nieuw blok `tenant.components.demoRebuild` (`enabled`, `confirmWipe`,
`schedule`, standaard `0 2 * * *`). Demo-omgevingen worden herbouwd tussen
02:00 en 04:00 Europe/Amsterdam (besluit Ruben, 23 december 2026): de
deadline van de Job is `7140 - 60 x startminuut`, zodat de run om 04:00 klaar
is. Een tenant die het aanzet, krijgt een eigen Application
`nc-<tenant>-demo-rebuild` (ApplicationSet `nextcloud-tenant-demo-rebuild`,
chart `charts/tenant-demo-rebuild`) met een CronJob die elke nacht de PVC's van
Nextcloud en Postgres wist. Argo en de StatefulSet brengen de tenant daarna
terug als verse installatie, met de apps uit de hook en de demo-data van
OpenRegister. Vervangt de momentopname-aanpak van #147 (besluit Ruben,
23 december 2026): geen gouden momentopname, geen `pods/exec`, geen
admission policy.

Alleen tenants op de lijst van demo-tenants van het platform
(`nextcloud-platform/values/demo-rebuild-tenants.yaml`, met zuiddrecht-prod)
kunnen het aanzetten; een tenantbestand alleen kan het niet. CODEOWNERS vraagt
de review van `@rjzondervan` en `@rubenvdlinde` voor die lijst aan, maar eist
hem niet; hoe de poort echt werkt, staat in de docs. De validator weigert een
lijst die geen geldige YAML of geen lijst is, en een element zonder tenantnaam
als `demoTenant` (ook `null`, `true` of `false`), zonder `reason`, dubbel, of
met een andere sleutel dan `demoTenant` en `reason` (ook via een merge key):
een element wint in de matrix van het tenantbestand en de cluster-Secret, dus
een `metadata` of `tenant` erin zou een adres uit git halen of de herbouw
aanzetten zonder het tenantbestand. Die check staat in `check-tenant-params.sh` (`--allowlist`, en bij
`--commit` op de lijst van die commit), dus ook de promotie-workflows draaien
hem vlak voor elke push naar `release` en `release-accept`. Een symlink als lijst
weigert hij, net als een symlink als tenantbestand.
De Job mag alleen schalen en de twee PVC's en de Postgres-pod weghalen, op
naam, en de PV's lezen: hij weigert als een volume niet op `reclaimPolicy:
Delete` staat. Egress alleen naar DNS en de API-server (`apiServer.cidrs`,
losse adressen als `/32`, elk octet 0 tot en met 255 zonder voorloopnul). Die
adressen staan niet in deze repo: de ApplicationSet leest ze uit de annotatie
`nextcloud.platform/apiserver-cidrs` op de cluster-Secret van Argo met het
label `nextcloud.platform/demo-rebuild: "true"`, die het platform zet; zonder
die annotatie rendert de chart niet. Een tenantbestand mag geen top-level
sleutel hebben die in de matrix een param van de cluster-Secret of de lijst
kan overschrijven (`metadata`, `name`, `nameNormalized`, `server`, `project`,
`values`, `demoTenant`, `reason`, `path`, `allowlist`):
`validate_tenant_reserved_top_level_keys` weigert dat in elk tenantbestand.
`validate-values.sh` controleert het blok (bevestiging, boolean, een start
tussen 02:00 en 02:42, alleen eigen Postgres, geen S3, een opstartbudget van
minstens een uur); `classify-change.sh` maakt aanzetten tot een
platformwijziging. Nieuwe suite `tests/run-demo-rebuild-tests.sh` (44 cases)
en 32 validator-cases. Geen bestaande tenant verandert: geen enkel
tenantbestand heeft `tenant.components.demoRebuild`, en de tenant-ApplicationSet is niet
aangeraakt. Elke fout van de validator telt één keer: `log_error` telt, er
staat geen extra `((ERRORS++))` achter (ook niet meer bij de conftest-check).
Zie `docs/DEMO-REBUILD.md`.
