### Toegevoegd — 2026-10-14 (nachtelijke demo-reset, uit tenzij aangezet)

Een openbare demo-tenant vult zich met wat bezoekers maken. Nieuwe opt-in
component `tenant.components.demoReset` zet zo'n tenant elke nacht terug naar
een gouden momentopname en laadt daarna de voorbeeldsets opnieuw. Aanleiding:
de demogemeente Zuiddrecht (`zuiddrecht-prod`).

Nieuwe lokale chart `charts/tenant-demo-reset` en een aparte ApplicationSet
`nextcloud-tenant-demo-reset` met een post-selector op
`tenant.components.demoReset.enabled`. Zelfde afweging als
`nextcloud-tenant-routes`: geen vierde source in `nextcloud-tenants`, dus de
bestaande tenant-Applications veranderen niet.

De chart levert een ServiceAccount met `pods` get/list en `pods/exec` (dat is
in deze namespace ook secret-lezen, dus tier-0 voor de tenant),
het script als ConfigMap, een nachtelijke CronJob en een CronJob
`demo-reset-golden` die een mens afvuurt. Alles loopt via `kubectl exec` in de
bestaande pods. De momentopname is een template-database in de eigen Postgres
plus een kopie van de datamap op dezelfde PVC.

Veiligheid: `confirmWipe` moet de tenantnaam herhalen (validator, chart en
script). De reset stopt voordat er iets gewist is bij een S3 primary
objectstore, een andere instanceid, of een database en map van verschillende
momenten. Faalt hij daarna, dan blijft de onderhoudsmodus aan. Redis wordt
alleen voor deze instantie geleegd (`occ memcache:distributed:clear`).

Validator: achtentwintig nieuwe cases (vijftien voor de component, zes voor
`limitApps`, zeven uit de review). Nieuwe suite
`nextcloud-platform/tests/run-demo-reset-tests.sh`, gedraaid door
`scripts/verify.sh`. Docs: `docs/DEMO-RESET.md`.

Optioneel `limitApps` (`apps` + `exceptGroups`): na de voorbeeldsets zet de
reset elke app uit `apps` aan voor alle groepen behalve `exceptGroups`, per app
apart; alleen een app die Nextcloud uitdrukkelijk niet tot groepen laat
beperken gaat aan voor iedereen, met een WARN. Elke andere fout zet de app uit. Nodig omdat een set groepen aanmaakt die in de momentopname nog
niet bestaan, en omdat de install-hook bij een pin-bump een groepsbeperking
laat vervallen. Eerste gebruik: werkplek-apps alleen voor medewerkers in
Zuiddrecht, inwoners zien het portaal.

Na de review (Strict, #147): uitzetten haalt de CronJobs weg (geen
`preserveResourcesOnDeletion`); de reset weigert vóór het wissen een
momentopname van een andere Nextcloud-versie, onderhoudsmodus van iemand
anders, pods die niet Ready zijn en te weinig ruimte; een herstart na een halve
wissel werkt zonder live database (marker `reset-in-progress`); apps die na de
momentopname kwamen of nieuwer werden, worden per app rechtgezet, nooit met
`occ upgrade`; SIGTERM zet de onderhoudsmodus nog uit; standaardtijd 01:30
Europe/Amsterdam, vóór het onderhoudsvenster. Het Job-token is omheind met een
egress-NetworkPolicy en een ValidatingAdmissionPolicy
(`platform/demo-reset-admission`, Kubernetes 1.30+), het image staat op digest,
`tenant-operator` mag de CronJobs niet afvuren, de golden-Job eist
`demo-reset/requested-by` en weigert permanente app-wachtwoorden en
OAuth2-clients, en de momentopname is van root. Een tenantbestand dat de reset
aanzet, classificeert als `platform`.

**Openstaand:** de ApplicationSet komt pas na een handmatige sync van
`nextcloud-platform-bootstrap`. Het image `alpine/k8s:1.29.2` is op digest
gepind, maar staat nog niet in een eigen registry. Nooit op een cluster
gedraaid.
