---
last_reviewed: 2026-12-28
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

Een tweede persoon die de lijst goedkeurt, is op dit moment een afspraak en
geen technische poort. Hoe dat zit, staat onder
[Wie de lijst kan wijzigen](#wie-de-lijst-kan-wijzigen).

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
naar de adressen van de API-server in `apiServer.cidrs`. Die komen uit een
annotatie op de cluster-Secret van Argo, niet uit deze repo (zie
[Voorwaarden](#voorwaarden)).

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
aan dat bestand als platform; wie hem goedkeurt, staat onder
[Wie de lijst kan wijzigen](#wie-de-lijst-kan-wijzigen)):

```yaml
- demoTenant: zuiddrecht-prod
  reason: >-
    Demogemeente Zuiddrecht, een publieke demo met alleen voorbeelddata.
```

Zet daar alleen een publieke demo zonder echte gegevens op, met de reden.

`validate-values.sh` weigert de lijst als hij geen geldige YAML is, geen lijst
is (een lege lijst is `[]`), een element geen map is, een `demoTenant`
ontbreekt, `null` is, geen string is of geen tenantnaam is (kleine letters,
cijfers, streepjes, dus ook geen glob), een `reason` ontbreekt of leeg is,
een tenant er twee keer op staat, of een element een andere sleutel heeft dan
`demoTenant` en `reason` (ook via een merge key, en een merge key zelf). Een
element is een param-set van het eerste kind van de matrix en wint: een
`metadata` erin zou de annotatie van de cluster-Secret overschrijven, een
`tenant` erin de herbouw aanzetten zonder dat het tenantbestand dat doet.

In elk tenantbestand weigert `validate-values.sh` bovendien de top-level
sleutels `metadata`, `name`, `nameNormalized`, `server`, `project`, `values`,
`demoTenant`, `reason`, `path` en `allowlist`: in de matrix zouden ze de
params van de cluster-Secret of de lijst overschrijven. Een merge key op dat
niveau, en een bestand dat yq niet kan lezen, weigert hij ook (zie
[Waarom zo](#waarom-zo)).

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
het mergevenster (ma t/m do, 17:00 tot 07:00) en canary. Uitzetten blijft
tenant-additief, zodat stoppen snel kan.

### Voorwaarden

- De adressen van de Kubernetes API-server staan op het cluster. Deze repo is
  publiek en er komt geen clusteradres in, ook geen intern adres: dat zegt
  iets over hoe het cluster is opgebouwd. De ApplicationSet leest ze uit een
  annotatie op de cluster-Secret van Argo voor `in-cluster`. Het platform zet
  daar één keer met de hand:

  - het label `nextcloud.platform/demo-rebuild: "true"`, waarop de
    clusters-generator de Secret kiest;
  - de annotatie `nextcloud.platform/apiserver-cidrs`, komma-gescheiden, elk
    adres als `/32`, bijvoorbeeld `"<a.b.c.d>/32,<e.f.g.h>/32"`.

  De adressen zijn die uit
  `kubectl get endpointslice -n default -l kubernetes.io/service-name=kubernetes`
  plus het ClusterIP van de service `default/kubernetes`
  (`kubectl get service -n default kubernetes -o jsonpath='{.spec.clusterIP}'`).
  Sommige CNI's toetsen een NetworkPolicy voor de vertaling naar het endpoint,
  andere erna; daarom allebei.

  Kijk eerst of er al een cluster-Secret voor `in-cluster` is, zodat je er
  geen tweede naast zet of een bestaande overschrijft:

  ```bash
  kubectl get secret -n argocd -l argocd.argoproj.io/secret-type=cluster
  ```

  Is er een, zet dan label en annotatie op die Secret:

  ```bash
  kubectl label secret -n argocd <secret> nextcloud.platform/demo-rebuild=true
  kubectl annotate secret -n argocd <secret> \
    nextcloud.platform/apiserver-cidrs='<a.b.c.d>/32,<e.f.g.h>/32'
  ```

  Is er geen, maak hem dan zo:

  ```yaml
  apiVersion: v1
  kind: Secret
  metadata:
    name: in-cluster
    namespace: argocd
    labels:
      argocd.argoproj.io/secret-type: cluster
      nextcloud.platform/demo-rebuild: "true"
    annotations:
      nextcloud.platform/apiserver-cidrs: "<a.b.c.d>/32,<e.f.g.h>/32"
  stringData:
    name: in-cluster
    server: https://kubernetes.default.svc
  ```

  Zet het label op die ene Secret en op geen andere: de Application gaat
  altijd naar `https://kubernetes.default.svc`, dus de adressen moeten die van
  dit cluster zijn. Zonder de Secret of het label maakt de ApplicationSet
  niets. Zonder de annotatie, of met een lege, wordt `apiServer.cidrs` `[]` en
  weigert de chart te renderen. Een adres dat geen `/32` is, een octet boven
  255 of een voorloopnul heeft, rendert ook niet. #227 (Nextcloud Office, in
  review) volgt hetzelfde patroon met `nextcloud.platform/pod-cidrs`.
- Voor de eerste tenant de echte uitvoer van de geneste matrix één keer
  nakijken op accept:
  `argocd appset generate nextcloud-platform/argo/applicationsets/nextcloud-tenant-demo-rebuild.yaml`.
  De suite toetst de opbouw van de generators en een nagebouwd model van de
  binnenste matrix, niet wat Argo ervan maakt.
- De ApplicationSet zelf komt binnen via `nextcloud-platform-bootstrap` (geen
  `automated`); die moet een mens syncen.
- De generator leest tenantbestanden van `release`, en de chart volgt dezelfde
  ref als de tenant (`release-accept` voor accept). Een prod-tenant krijgt de
  herbouw pas na promotie naar `release`.
- `nc-<tenant>` moet `selfHeal` aan hebben (de ApplicationSet
  `nextcloud-tenants` zet dat voor elke tenant).

## Wie de lijst kan wijzigen

Wat er nu echt geldt voor een wijziging aan
`nextcloud-platform/values/demo-rebuild-tenants.yaml`:

- `classify-change.sh` ziet de wijziging als platform. Die PR krijgt dus geen
  automatische promotie en vraagt het label `change/platform`.
- CODEOWNERS noemt `@rjzondervan` en `@rubenvdlinde`. GitHub vraagt hun
  review aan, maar eist hem niet: de ruleset van `main` (26607527) heeft
  alleen de regels `deletion`, `non_fast_forward` en
  `required_status_checks`, geen `pull_request`-regel.
- Ook een `pull_request`-regel met `require_code_owner_review` zou op zichzelf
  geen tweede persoon afdwingen. De ruleset heeft twee bypass-actoren met
  `bypass_mode: always`: `OrganizationAdmin` en het team `developers`. Beide
  code owners zitten in allebei, dus elk van hen kan een eigen lijst-PR alleen
  mergen.
- Het label `change/platform` is geen poort: de auteur van de PR zet het
  zelf. Het mergevenster (ma t/m do, 17:00 tot 07:00) bestaat alleen in
  `.github/workflows/scheduled-merge.yaml`, en die pakt alleen PR's met een
  label `merge-wave/<n>` op. Wie schrijfrechten heeft, kan een PR met groene
  checks op elk moment met de hand mergen.

Een tweede persoon is dus een afspraak. Wat de lijst technisch wel regelt: een
tenant komt er alleen op met een aparte platformwijziging in een eigen
bestand, en de ApplicationSet, de chart, het script en de validator weigeren
een tenant die er niet op staat.

Wat een `pull_request`-regel op `main` daarnaast zou doen:

- `scheduled-merge.yaml` merget met `GITHUB_TOKEN`, zonder `--admin`. Een
  lijst-PR zonder goedkeuring faalt dan op `gh pr merge`. Dat is wat je wilt,
  maar de workflow escaleert die fout en stopt met `exit 1` (in de stap
  "Merge, valideer en promoveer", direct na `gh pr merge`), zodat de rest van
  de wachtrij in die run niet meer aan bod komt.
- De automatische revert na een kapotte canary, in dezelfde stap, is een
  directe push: `git push origin HEAD:main`. Een `pull_request`-regel staat
  die niet toe.

Of die regel er komt en of de bypass-lijst verandert, is een besluit van
Robert over de ruleset van `main`, los van deze component.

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
  platformeigenaren en schrijfrechten op deze repo. CODEOWNERS zorgt nu alleen
  dat hun review wordt aangevraagd; afdwingen doet het niet (zie
  [Wie de lijst kan wijzigen](#wie-de-lijst-kan-wijzigen)).
- **Weigeren bij `reclaimPolicy: Retain`, niet zelf opruimen.** Een PV heeft
  geen vaste naam. Zelf opruimen zou `delete` op alle PV's van het cluster
  vragen; nu is alleen `get` nodig.
- **Eerst de PVC's op verwijderen, dan schalen.** `nc-<tenant>` heeft
  `selfHeal` aan en zet de replica's bij een sync terug. Bij eerst schalen kan
  een pod terugkomen op het oude volume. Een pod met een PVC op verwijderen
  plant de scheduler niet in.
- **De adressen van de API-server uit een annotatie op de cluster-Secret.**
  Besluit van Robert. Deze repo is publiek, en ook een intern adres zegt iets
  over hoe het cluster is opgebouwd. De annotatie staat op het cluster en komt
  via een clusters-generator in de Application. Dat er geen adres uit git
  komt, hangt aan twee checks in `check-tenant-params.sh`, want zowel het
  tenantbestand als de lijst zit in het eerste kind van de matrix, dat wint.
  `validate-values.sh` draait ze op de PR, en de promotie-workflows draaien
  ze vlak voor elke push naar `release` en `release-accept` op die commit,
  zodat ook een merge met bypass er niet langs komt.
  `validate_tenant_reserved_top_level_keys` weigert in elk tenantbestand de
  top-level sleutels die in de matrix een param van de cluster-Secret of de
  lijst kunnen overschrijven (zie het punt over top-level sleutels
  hieronder), en faalt dicht als yq het bestand niet kan lezen.
  `validate_demo_rebuild_allowlist` weigert in elk element van de lijst elke
  sleutel behalve `demoTenant` en `reason`. Het faalt
  dicht: zonder Secret geen Application, zonder annotatie geen render.
  Afgevallen: een serviceregel van Calico (de API `projectcalico.org/v3` staat
  niet op het cluster), Helm `lookup` (altijd leeg onder `helm template` van
  Argo), een aparte private values-repo (die wil Robert niet erbij) en een Job
  die zijn eigen egress opent (die heeft eerst API-toegang nodig, en een pod
  die zijn eigen NetworkPolicy schrijft, kan alles openzetten). Eén
  sleutelvorm voor de vloot: `nextcloud.platform/<wat>`. #227 (Nextcloud
  Office, in review) volgt hetzelfde patroon met
  `nextcloud.platform/pod-cidrs`.
- **De clusters-generator als tweede kind van de buitenste matrix.** Een
  matrix vult de templates van zijn tweede kind in met de params van het
  eerste. Stond de clusters-generator eerst, dan zou het pad
  `tenant-{{ .demoTenant }}.yaml` in de binnenste matrix worden ingevuld met
  de params van het cluster, waar `demoTenant` niet in zit. Dat is gelezen uit
  hoe Argo een matrix opbouwt, niet op het cluster gezien; `argocd appset
  generate` op accept bevestigt het.
- **Geen top-level `metadata`, `name`, `server` en dergelijke in een
  tenantbestand.** Argo voegt de params van de twee kinderen van een matrix
  samen met mergo, met overschrijven en diep in geneste maps, en het eerste
  kind wint. Hier is dat de binnenste matrix, met elke top-level sleutel van
  het tenantbestand als param. Een tenantbestand met
  `metadata.annotations."nextcloud.platform/apiserver-cidrs"` zou de annotatie
  van de cluster-Secret dus overschrijven. `classify-change.sh` ziet zo'n
  bestand bewust als een gewone tenantwijziging: de sleutel staat in een
  tenantbestand en hoort bij de tenant. De bewaking is
  `check-tenant-params.sh`, op twee plekken: `validate-values.sh` draait hem
  op de PR, en `promote-tenant-changes.yaml` en `scheduled-merge.yaml`
  draaien hem vlak voor elke push naar `release` en `release-accept` op de
  commit die ze promoveren. Een merge met bypass slaat de PR-check over,
  maar niet die bij de promotie: weigert hij, dan schuift geen ref en opent
  de workflow een issue. Het script weigert `metadata`, `name`,
  `nameNormalized`, `server`, `project` en `values` (de params van de
  clusters-generator), `demoTenant` en `reason` (de lijst) en `path` en
  `allowlist` (de padparams), ook via een merge key, een tweede document of
  een lijst. Verder weigert hij wat yq en Argo verschillend lezen: een merge
  key op het hoogste niveau (yq laat bij `explode(.)` een merge key met een
  inline map vallen), een tag buiten `!!map`, `!!seq`, `!!str`, `!!int`,
  `!!float`, `!!bool`, `!!null` en `!!merge`, ook op een sleutel (go-yaml
  decodeert een `!!binary`-sleutel naar de tekst erachter), een submap onder
  `values/tenants/` (de legacy glob van Argo laat `*` over `/` lopen) en een
  symlink (git geeft het pad, Argo de inhoud). Kan yq het bestand niet
  lezen, dan weigert hij het ook. Afgevallen: de
  clusters-generator als eerste kind, zodat de cluster wint. Dan krijgt het
  pad in de binnenste matrix de verkeerde params (vorige punt), en een sleutel
  die op de Secret ontbreekt, vult het tenantbestand bij een diepe merge nog
  steeds aan. Gelezen uit `matrix.go` en mergo, niet op het cluster gezien;
  welke versie van Argo draait, bevestigt het platform.
- **Alleen `/32` in `apiServer.cidrs`, elk octet 0 tot en met 255 zonder
  voorloopnul.** De API-server en het ClusterIP van `default/kubernetes` zijn
  losse adressen. Een breder prefix zet de egress op 443 en 6443 weer open
  voor veel meer dan de API-server. Een octet boven 255 weigert de API-server
  ook, maar de chart zegt dan zelf wat er mis is. Een voorloopnul
  (`010.0.0.1/32`) is dubbelzinnig: sommige parsers lezen hem als octaal. Eén
  regex met strikte octetten vangt beide; `0.0.0.0/32` weigert de chart
  apart.
- **Het venster 02:00 tot 04:00.** Besluit van Ruben op 23 december 2026. De
  run is om 04:00 klaar, wanneer in de winter het onderhoudsvenster van
  Nextcloud begint, zodat de twee elkaar niet raken.

## Niet getest op een cluster

De suite `nextcloud-platform/tests/run-demo-rebuild-tests.sh` draait het
script tegen een nep-kubectl die de regels van een cluster nabootst. Op een
echt cluster nog te bevestigen: wat Argo van de geneste matrix met de
clusters-generator maakt (`argocd appset generate`, zie
[Voorwaarden](#voorwaarden)), de RBAC van `kubectl scale` en `kubectl
delete` met deze image, dat de scheduler een pod met een PVC op verwijderen
niet inplant, en de duur van de herinstallatie per tenant.
