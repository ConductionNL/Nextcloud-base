### Toegevoegd — 2026-12-23 (nachtelijke herbouw van een demo-tenant, uit tenzij aangezet)

Nieuw blok `tenant.components.demoRebuild` (`enabled`, `confirmWipe`,
`schedule`). Een tenant die het aanzet, krijgt een eigen Application
`nc-<tenant>-demo-rebuild` (ApplicationSet `nextcloud-tenant-demo-rebuild`,
chart `charts/tenant-demo-rebuild`) met een CronJob die elke nacht de PVC's van
Nextcloud en Postgres wist. Argo en de StatefulSet brengen de tenant daarna
terug als verse installatie, met de apps uit de hook en de demo-data van
OpenRegister. Vervangt de momentopname-aanpak van #147 (besluit Ruben,
23 december 2026): geen gouden momentopname, geen `pods/exec`, geen
admission policy.

De Job mag alleen schalen en de twee PVC's en de Postgres-pod weghalen, op
naam. `validate-values.sh` controleert het blok (bevestiging, boolean,
schema buiten het onderhoudsvenster, alleen eigen Postgres, geen S3, een
opstartbudget van minstens een uur); `classify-change.sh` maakt aanzetten tot
een platformwijziging. Nieuwe suite `tests/run-demo-rebuild-tests.sh` (23
cases) en 26 validator-cases. Geen bestaande tenant verandert: geen enkel
tenantbestand heeft `tenant.components`, en de tenant-ApplicationSet is niet
aangeraakt. Zie `docs/DEMO-REBUILD.md`.
