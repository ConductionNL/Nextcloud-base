---
last_reviewed: 2026-12-23
owner: info@conduction.nl
---

# Nachtelijke herbouw van een demo-tenant

Een demo-tenant komt elke nacht terug als verse installatie, met de demo-data
erin. Alles wat bezoekers overdag maakten (accounts, verzoeken, dossiers,
uploads) is dan weg. Er is geen momentopname en geen extern hulpmiddel: de
tenant wordt opnieuw opgebouwd uit git, net als op de eerste dag.

Aanzetten vraagt twee dingen: de tenant staat op de lijst van demo-tenants
van het platform (`nextcloud-platform/values/demo-rebuild-tenants.yaml`), en
zijn eigen tenantbestand zet `tenant.components.demoRebuild` aan. Een
tenantbestand alleen kan de herbouw dus nooit aanzetten, ook niet op een
productie-tenant van een klant.

Wie de lijst bewaakt: CODEOWNERS noemt `@rjzondervan` en `@rubenvdlinde` als
eigenaren van de lijst. GitHub telt de goedkeuring van de auteur van een PR
niet mee, dus een tenant op de lijst zetten vraagt dan een tweede persoon.
Dat dwingt GitHub pas af als de ruleset van `main` een `pull_request`-regel
met `require_code_owner_review` heeft; zonder die regel is het label
`change/platform` met het mergevenster de enige poort.

## Hoe het werkt

De ApplicationSet `nextcloud-tenant-demo-rebuild` is een matrix: per tenant op
de lijst van demo-tenants leest hij alleen dat ene tenantbestand, en de
post-selector houdt alleen `components.demoRebuild.enabled: true` over. Zo'n
tenant krijgt een eigen Application, `nc-<tenant>-demo-rebuild`, met de chart
`charts/tenant-demo-rebuild`. Die chart levert een CronJob, een ServiceAccount
met een Role, een ClusterRole met binding (alleen `get` op
persistentvolumes), een ConfigMap met het script en een NetworkPolicy. De
chart en het script controleren zelf nog eens dat de tenant op de lijst
staat. De tenant-Application `nc-<tenant>` verandert
niet.

Elke nacht doet de Job (`files/demo-rebuild.sh`):

1. Controles: de lijst van demo-tenants, de bevestiging, de namespace, beide
   workloads op minstens 1 replica, beide PVC's aanwezig, en beide volumes met
   `reclaimPolicy: Delete` (zie hieronder). Faalt er een, dan stopt hij met
   "Er is niets gewist." en draait de tenant gewoon door.
2. Zet `pvc/nextcloud-nextcloud` (datamap, config, apps) en
   `pvc/data-nextcloud-postgresql-0` (database) op verwijderen en schaalt
   Nextcloud en Postgres naar 0.
3. Wacht tot de oude PVC's echt weg zijn.
4. Zet de replica's terug als Argo dat nog niet deed.
5. Argo (selfHeal op `nc-<tenant>`) maakt de Nextcloud-PVC opnieuw; de
   StatefulSet maakt die van Postgres. Postgres draait initdb, Nextcloud
   installeert, de Conduction-apps-hook uit `values/common.yaml` haalt de
   gepinde apps op en OpenRegister laadt de demo-data, precies zoals bij een
   nieuwe tenant.
6. Wacht tot Postgres en Nextcloud weer Ready zijn. Lukt dat niet binnen de
   tijd, dan faalt de Job, zodat je het ziet.

Waarom eerst de PVC's en dan pas schalen: een sync van `nc-<tenant>` zet de
replica's uit git terug, ook die van de Deployment (`ignoreDifferences` geldt
alleen voor de vergelijking, niet voor wat een sync toepast). Een pod waarvan
de PVC op verwijderen staat, wordt niet ingepland. Zo start er nooit een pod op
een oud volume, wat Argo ook doet.

Wat blijft staan: `nextcloud-secrets` (ESO of script), dus ook het
adminwachtwoord; het certificaat; de Ingress; de Service. Wat de Job mag: de
Deployment en de StatefulSet lezen en schalen, de twee PVC's en de
Postgres-pod lezen en verwijderen, alles op naam; daarnaast `get` (geen
`list`) op persistentvolumes, om de reclaimPolicy te lezen. Geen `pods/exec`,
geen secrets, niets aanmaken. De egress van de Job gaat alleen naar DNS en
naar de adressen van de API-server in `apiServer.cidrs`.

### Reclaim policy

`values/common.yaml` gebruikt `storageClass: ""`, dus de standaard van het
cluster. Is de `reclaimPolicy` daarvan `Retain`, dan blijft na het wissen elk
oud volume als Released PV staan, met de demo-data van die dag erop: elke
nacht twee erbij. De Job leest daarom voor het wissen het PV achter elke PVC
en weigert ("Er is niets gewist.") als de policy niet `Delete` is, of als het
PV niet te lezen is. Hij verwijdert zelf geen PV's: die hebben geen vaste
naam, dus dat recht zou voor alle PV's van het cluster gelden. Staat het
cluster op `Retain`, zet dan de StorageClass (of de twee PV's) op `Delete`.

## Aanzetten

```yaml
tenant:
  name: zuiddrecht-prod
  dbType: postgres
  components:
    demoRebuild:
      enabled: true
      confirmWipe: zuiddrecht-prod   # letterlijk tenant.name
      schedule: "0 2 * * *"          # optioneel, 02:00 tot en met 02:42

# Elke nacht een eerste installatie: het opstartbudget moet die dragen.
startupProbe:
  failureThreshold: 360
```

Eerst de lijst, in een platform-PR (`classify-change.sh` ziet een wijziging
aan dat bestand als platform; de eigenaren uit CODEOWNERS keuren hem goed,
zie boven):

```yaml
- demoTenant: zuiddrecht-prod
  reason: >-
    Demogemeente Zuiddrecht, een publieke demo met alleen voorbeelddata.
```

Zet daar alleen een publieke demo zonder echte gegevens op, met de reden.

`validate-values.sh` weigert het blok als:

- de tenant niet op de lijst van demo-tenants staat;

- `enabled` geen echte boolean is (`"true"`, `yes` en `~` niet; `True` telt als
  aan en wordt dus ook gecontroleerd);
- `confirmWipe` niet letterlijk de tenantnaam is;
- `tenant.namespace` afwijkt van de tenantnaam;
- `dbType` niet `postgres` is (een gedeelde database, `external`, wissen valt
  erbuiten);
- de bestanden in S3 staan (`tenant.canary`, `nextcloud.objectStore.s3` of een
  objectstore-config) of er een aparte data-PVC is
  (`persistence.nextcloudData.enabled`);
- het schema buiten het herbouwvenster valt (zie hieronder): geen vijf
  velden, een ander uur dan 2, een minuut die geen enkel getal is, of een
  start na 02:42. De chart weigert zo'n schema ook zelf te renderen;
- het opstartbudget (`initialDelaySeconds + periodSeconds x failureThreshold`
  van de startupProbe, uit tenantbestand, env en common) onder 3600 seconden
  ligt. Gemeten op 22 december 2026: een eerste installatie met 16 apps duurt
  ongeveer 45 minuten. Met de prod-waarden (30 s, 10 s) betekent dat
  `failureThreshold: 360`; zuiddrecht-prod heeft nu 180 (ruim 30 minuten).

Aanzetten of het blok wijzigen terwijl het aan staat, is voor
`classify-change.sh` een platformwijziging: geen automatische promotie, wel
het venster en canary. Uitzetten blijft tenant-additief, zodat stoppen snel
kan.

Voorwaarden:

- `apiServer.cidrs` in `charts/tenant-demo-rebuild/values.yaml` is ingevuld met
  de adressen van de Kubernetes API-server van het cluster. Die staan niet in
  deze repo; leeg rendert de chart niet. Haal ze uit
  `kubectl get endpointslice -n default -l kubernetes.io/service-name=kubernetes`
  plus het ClusterIP van de service `default/kubernetes`, elk als `/32`.
- Voor de eerste tenant de echte uitvoer van de matrix één keer nakijken op
  accept: `argocd appset generate` op `nextcloud-tenant-demo-rebuild`. De suite
  toetst een nagebouwd model van de matrix, niet wat Argo ervan maakt.
- De ApplicationSet zelf komt binnen via `nextcloud-platform-bootstrap` (geen
  `automated`); die moet een mens syncen.
- De generator leest tenantbestanden van `release`, en de chart volgt dezelfde
  ref als de tenant (`release-accept` voor accept). Een prod-tenant krijgt de
  herbouw pas na promotie naar `release`.
- `nc-<tenant>` moet `selfHeal` aan hebben (de ApplicationSet
  `nextcloud-tenants` zet dat voor elke tenant).

## Het herbouwvenster: 02:00 tot 04:00

Demo-omgevingen worden herbouwd tussen 02:00 en 04:00 Europe/Amsterdam
(besluit Ruben, 23 december 2026). Om 04:00 begint in de winter ook het
onderhoudsvenster van Nextcloud (03:00 tot 07:00 UTC,
`maintenance_window_start` in `values/common.yaml`).

De run moet dus na 02:00 starten en om 04:00 klaar zijn. De chart rekent de
deadline van de Job uit de startminuut M van het schema (02:M):

```
activeDeadlineSeconds = 7200 - 60 (startingDeadlineSeconds) - 60 x M
```

`startingDeadlineSeconds: 60` zit erin, zodat ook een Job die tot een minuut te
laat start om 04:00 klaar is. Binnen de deadline wacht het script ten hoogste
300 s op de oude PVC's en 600 s op Postgres, met 120 s marge voor de rest;
Nextcloud krijgt wat overblijft (`7140 - 60 x M - 1020`). Dat moet minstens een
uur zijn (de eerste installatie, gemeten ongeveer 45 minuten, en hetzelfde uur
dat de startupProbe moet dragen). Dat lukt tot en met minuut 42:

| Start | activeDeadlineSeconds | Wachttijd Nextcloud | Uiterlijk klaar |
|---|---|---|---|
| 02:00 | 7140 | 6120 s | 04:00 |
| 02:30 | 5340 | 4320 s | 04:00 |
| 02:42 | 4620 | 3600 s | 04:00 |
| 02:43 of later | geweigerd | | |

Een run die om 04:00 nog niet klaar is, stopt (de Job faalt); de trap zet de
replica's terug, de installatie in de pod loopt door.

Zomertijd: op de laatste zondag van maart bestaat 02:00 tot 03:00 niet. Hoe
de CronJob-controller daar met een schema om 02:M omgaat (overslaan of om
03:00 starten) is niet op het cluster nagegaan; in het tweede geval loopt die
ene run tot uiterlijk 05:00. In oktober valt 02:00 tot 03:00 twee keer; de
controller start de run één keer.

## Wat het kost

Elke nacht is de tenant ongeveer drie kwartier weg, tussen 02:00 en 04:00: zo
lang duurt een eerste installatie met de apps van zuiddrecht-prod. Elke nacht haalt de hook alle
gepinde apps opnieuw van GitHub; valt GitHub weg of zit een release niet meer
op zijn plek, dan komt de tenant zonder die app op en faalt de Job op de
wachttijd.

## Met de hand starten

Alleen platform-admin; tenant-operators mogen deze CronJob in Argo CD niet
afvuren (`argo/projects/nextcloud-platform.yaml`).

```bash
NS=zuiddrecht-prod
JOB="demo-rebuild-handmatig-$(date +%s)"
kubectl create job -n "$NS" --from=cronjob/demo-rebuild "$JOB"
kubectl logs -n "$NS" -f "job/$JOB"
```

## Als het faalt

| Waar | Wat je ziet | Wat te doen |
|---|---|---|
| Controles (stap 1) | Job `Failed`, laatste regel "Er is niets gewist." | De oorzaak staat in de FOUT-regel. De tenant draait door. |
| Na het wissen | "AFGEBROKEN na het wissen" | De replica's staan weer aan. Start de Job opnieuw (commando hierboven); hij maakt het af. |
| Nextcloud-PVC komt niet terug | "sync nc-<tenant>" in de FOUT-regel | Argo heeft de PVC niet opnieuw gemaakt: sync `nc-<tenant>`. |
| Nextcloud niet Ready | "Nextcloud is na ...s niet Ready" | `kubectl logs deployment/nextcloud -c nextcloud`: meestal een app-download of migratie. |

Een run die halverwege stopte, laat nooit een pod op een oud volume starten.
Komt Nextcloud op met een lege datamap terwijl de database nog de oude is (de
Job stopte precies tussen de twee verwijderingen), dan faalt de installatie;
de Job opnieuw starten lost dat op.

## Uitzetten

`enabled: false` of het blok weghalen. De Application valt weg en de
resources-finalizer neemt CronJob, Role, ServiceAccount, ConfigMap en
NetworkPolicy mee (`preserveResourcesOnDeletion: false`). Er blijft niets
achter: de herbouw heeft geen eigen opslag.

Een tenant verwijderen (`REMOVING-TENANT.md`) neemt `nc-<tenant>-demo-rebuild`
vanzelf mee, omdat het tenantbestand verdwijnt.

## Waarom zo

De keuzes in deze component, met de reden erbij:

- **Elke nacht een verse installatie uit git, geen momentopname.** De demo-data
  komt al vanzelf bij een eerste installatie (de app-hook in
  `values/common.yaml` en de OpenRegister-config van de tenant). Een gouden
  momentopname (#147) vroeg `pods/exec`, dus een token dat secrets kan lezen,
  plus een template-database, en een fout in de momentopname kwam elke nacht
  terug. Een verse installatie heeft niets van dat alles nodig.
- **Een lijst van het platform in plaats van een veld als `tenant.purpose`.**
  Een veld in het tenantbestand staat in hetzelfde bestand, en dus in dezelfde
  PR, als het aanzetten zelf. Het bewijst dan niet dat iemand anders de tenant
  als demo heeft erkend. De lijst is een apart platformbestand.
- **Twee personen in CODEOWNERS, geen team.** Er is geen team met precies de
  platformeigenaren en schrijfrechten op deze repo. Met twee personen keurt
  altijd de ander goed, omdat GitHub de goedkeuring van de auteur niet
  meetelt. Afgedwongen wordt dat pas met een `pull_request`-regel met
  `require_code_owner_review` op `main`.
- **Weigeren bij `reclaimPolicy: Retain`, niet zelf opruimen.** Een PV heeft
  geen vaste naam. Zelf opruimen zou `delete` op alle PV's van het cluster
  vragen; nu is alleen `get` nodig.
- **Eerst de PVC's op verwijderen, dan schalen.** `nc-<tenant>` heeft
  `selfHeal` aan en zet de replica's bij een sync terug. Bij eerst schalen kan
  een pod terugkomen op het oude volume. Een pod met een PVC op verwijderen
  plant de scheduler niet in.
- **Alleen `/32` in `apiServer.cidrs`.** De API-server en het ClusterIP van
  `default/kubernetes` zijn losse adressen. Een breder prefix zet de egress op
  443 en 6443 weer open voor veel meer dan de API-server.
- **Het venster 02:00 tot 04:00.** Besluit van Ruben op 23 december 2026. De
  run is om 04:00 klaar, wanneer in de winter het onderhoudsvenster van
  Nextcloud begint, zodat de twee elkaar niet raken.

## Niet getest op een cluster

De suite `nextcloud-platform/tests/run-demo-rebuild-tests.sh` draait het
script tegen een nep-kubectl die de regels van een cluster nabootst. Op een
echt cluster nog te bevestigen: de RBAC van `kubectl scale` en `kubectl
delete` met deze image, dat de scheduler een pod met een PVC op verwijderen
niet inplant, en de duur van de herinstallatie per tenant.
