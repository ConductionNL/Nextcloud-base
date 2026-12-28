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
kunnen het aanzetten; een tenantbestand alleen kan het niet. CODEOWNERS
noemt `@rjzondervan` en `@rubenvdlinde` voor die lijst, en de validator
weigert een `demoTenant` die geen tenantnaam is of dubbel staat. De Job mag
alleen schalen en de twee PVC's en de Postgres-pod weghalen, op naam, en de
PV's lezen: hij weigert als een volume niet op `reclaimPolicy: Delete` staat.
Egress alleen naar DNS en de API-server (`apiServer.cidrs`, losse adressen als
`/32`, per cluster in te vullen). `validate-values.sh` controleert het blok (bevestiging, boolean,
een start tussen 02:00 en 02:42, alleen eigen Postgres, geen S3, een
opstartbudget van minstens een uur); `classify-change.sh` maakt aanzetten tot
een platformwijziging. Nieuwe suite `tests/run-demo-rebuild-tests.sh` (33
cases) en 31 validator-cases. Geen bestaande tenant verandert: geen enkel
tenantbestand heeft `tenant.components`, en de tenant-ApplicationSet is niet
aangeraakt. Zie `docs/DEMO-REBUILD.md`.
