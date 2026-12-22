---
last_reviewed: 2026-10-14
owner: info@conduction.nl
---

# Demo-reset: een demo-tenant elke nacht terug naar een vaste stand

Een openbare demo vult zich met wat bezoekers maken: accounts, verzoeken,
dossiers, uploads. Met `tenant.components.demoReset` zet je zo'n tenant elke
nacht terug naar een gouden momentopname. Daarna laadt hij de voorbeeldsets
opnieuw, zodat relatieve datums weer vanaf vandaag tellen.

> **Dit wist elke nacht alles wat bezoekers maakten.** Zet het alleen aan op een
> demo-tenant. De validator en de chart eisen daarom dat
> `confirmWipe` letterlijk de tenantnaam herhaalt.

## Hoe het werkt

Een eigen ApplicationSet, `nextcloud-tenant-demo-reset`, rendert
`charts/tenant-demo-reset` in de namespace van de tenant. Dat gebeurt alleen
voor een tenant met `components.demoReset.enabled: true`. Voor de rest van de
vloot levert hij niets op. De bestaande `nc-<tenant>`-Applications veranderen
niet; zie de toelichting in de ApplicationSet voor waarom dit geen vierde
source is.

De chart levert zeven resources:

| Resource | Wat |
|---|---|
| ServiceAccount, Role, RoleBinding `demo-reset` | Pods vinden en er een commando in starten (`pods` get/list, `pods/exec`). Niets buiten de namespace. Dat is wel secret-lezen: exec in de Postgres-primary en in de Nextcloud-container geeft het superuser-wachtwoord en de database-, Redis- en S3-gegevens. Behandel dit token als tier-0 voor de tenant. |
| ConfigMap `demo-reset-script` | Het script, `charts/tenant-demo-reset/files/demo-reset.sh`. |
| CronJob `demo-reset` | De nachtelijke reset. Standaard 01:30 Europe/Amsterdam: in winter en zomer vóór het onderhoudsvenster van Nextcloud (03:00 tot 07:00 UTC). |
| CronJob `demo-reset-golden` | De momentopname. Draait nooit vanzelf; een platform-admin vuurt hem af. |
| NetworkPolicy `demo-reset-egress` | De Job-pods bereiken alleen DNS, de API-server en de Nextcloud-pods. |

De Job doet alles via `kubectl exec` in de pods die er al staan. occ draait in
de Nextcloud-container, psql in de Postgres-container. Zo draaien ze altijd in
de versie die de tenant zelf draait. De Job heeft geen databasewachtwoord en
geen netwerkpad naar Postgres nodig.

### Wat de momentopname is

| Deel | Waar | Hoe terug |
|---|---|---|
| Database | `nextcloud_demo_golden` in de eigen Postgres, als template, zonder connecties | `CREATE DATABASE ... TEMPLATE`, dan twee renames. Een bestandskopie op de server. |
| Datamap | `/var/www/demo-reset/golden/data` op de PVC `nextcloud-nextcloud` | Live-inhoud weg, kopie terug. |

`/var/www/` is de subPath `root` van de Nextcloud-chart. Die valt buiten de
codeboom die de image bij een upgrade met rsync overschrijft.

`/var/www/demo-reset` en de momentopname zijn van root en niet schrijfbaar voor
groep of anderen. Code die als www-data draait, kan er dus niets in zetten dat
elke nacht terugkomt. Bij het terugzetten krijgt de datamap weer www-data als
eigenaar. Kanttekening: de pod heeft `fsGroup: 33` met
`fsGroupChangePolicy: OnRootMismatch`. Klopt de groep van de volume-root niet
meer, dan zet de kubelet bij het mounten de hele boom op groep 33 met
groepsschrijfrecht; de volgende momentopname zet het weer recht.

### Wat niet wordt teruggezet

| Wat | Waarom |
|---|---|
| `config/` | instanceid, passwordsalt en secret blijven van de draaiende tenant. De reset weigert een momentopname met een andere instanceid. |
| `custom_apps/` en `data/.conduction-apps-state` | Die zijn van de install-hook. De hook doet niets zolang zijn state klopt, dus de reset legt vóór het wissen vast welke apps de live tenant anders heeft dan de momentopname. Na het terugzetten zet hij een app die later kwam aan (`occ app:enable`) en een app die live uit staat weer uit. Een app die na de momentopname nieuwer werd, gaat uit en weer aan (zoals de install-hook het doet); dat draait de migraties van alleen die app. Database, code en hook-state passen dan weer bij elkaar. De reset draait nooit `occ upgrade`: die werkt ook elke ongepinde app-store-app bij. Wil Nextcloud daarna nog een upgrade, of heeft de momentopname een app op een nieuwere versie dan de code, dan stopt de reset: neem een nieuwe momentopname. Voor Nextcloud zelf werkt dat niet: draait de tenant een andere Nextcloud-versie dan de momentopname, dan weigert de reset voordat er iets gewist is: neem dan een nieuwe momentopname. |
| `nextcloud.log*`, `audit.log`, `conduction-apps.log` | Logs horen bij de draaiende tenant, niet bij de demo-stand. |

### Redis

De tenant gebruikt de gedeelde platform-Redis. Een `FLUSHALL` zou elke tenant
raken. De reset draait daarom `occ memcache:distributed:clear`. Dat wist alleen
de sleutels met de prefix van deze instantie (instanceid plus app-versies). Het
moet na `maintenance:mode --off`, want in onderhoudsmodus rekent Nextcloud met
een andere prefix.

De lokale cache (APCu) leeft in de php-fpm-master. De reset herlaadt php-fpm
(`kill -USR2 1`) zodat die leeg begint.

## Aanzetten

In het tenantbestand:

```yaml
tenant:
  name: zuiddrecht-prod
  dbType: postgres
  components:
    demoReset:
      enabled: true
      confirmWipe: zuiddrecht-prod
      exampleSets:
        - zuiddrecht
```

| Sleutel | Verplicht | Default | Betekenis |
|---|---|---|---|
| `enabled` | ja | | `true` of `false`, zonder aanhalingstekens. `false` (of het blok weg) haalt de CronJobs weg. |
| `confirmWipe` | als `enabled: true` | | Letterlijk `tenant.name`. |
| `schedule` | nee | `30 1 * * *` | Cron met vijf velden, in Europe/Amsterdam. |
| `paused` | nee | `false` | `true` zet de nachtelijke CronJob stil. |
| `exampleSets` | nee | leeg | Sets voor `occ openregister:example-set:install`. Vraagt `openregister` in `apps.enabled`. |
| `exampleSetMode` | nee | `install` | `install` of `reinstall` (eerst `example-set:remove`). |
| `exampleSetPasswordSecret` | nee | | Naam van een Secret in de namespace met sleutel `demo-password`. Dan krijgt install `--password-from-env`; het wachtwoord gaat via stdin. |
| `limitApps.apps` | nee | leeg | Apps die na de sets alleen aan staan voor alle groepen behalve `limitApps.exceptGroups`. Vraagt `exceptGroups`. |
| `limitApps.exceptGroups` | als `limitApps.apps` gezet is | leeg | Groepen die de apps níet krijgen, bv. `inwoners`. |

Een PR die dit blok aanzet, of wijzigt terwijl het aan staat, is een
platformwijziging, ook als hij alleen het tenantbestand raakt.
`classify-change.sh` zegt dan `platform`: label `change/platform`, merge in het
venster, geen automatische promotie naar `release`. Uitzetten (`enabled: false`
of het blok weg) blijft tenant-additief, zodat stoppen snel kan.

De validator weigert: een onbekende sleutel, `enabled` als tekst, een andere
`confirmWipe`, `dbType` anders dan postgres, `tenant.canary: true` (S3), een
ongeldig schema, sets zonder openregister, en `limitApps.apps` zonder
`exceptGroups`.

### Apps alleen voor medewerkers (`limitApps`)

Op een demo met inwoners-accounts horen werkplek-apps alleen bij medewerkers.
De groepen van medewerkers komen uit de voorbeeldset, dus de beperking moet na
het laden van de set opnieuw gezet worden: een set kan groepen aanmaken die in
de momentopname nog niet bestonden. Ook zet de install-hook bij een pin-bump een
app uit en weer aan, en dan vervalt een groepsbeperking.

```yaml
      limitApps:
        apps: [dashboard, mail, dossiq, pipelinq]
        exceptGroups: [inwoners]
```

Alleen een app die Nextcloud uitdrukkelijk niet tot groepen laat beperken
("can't be enabled for groups") gaat aan voor iedereen. Faalt het beperken om
een andere reden, dan zet de reset die app uit: liever een app weg dan
werkplek-apps open voor elke bezoeker. Faalt deze stap (ook: geen groep over,
of een groepsnaam die niet veilig door `occ` kan), dan faalt de Job zichtbaar.
De tenant staat dan al op de momentopname en blijft in de lucht. Een falende
voorbeeldset slaat deze stap niet over.

### install of reinstall

`example-set:install` laat objecten die er al staan met rust ("kept"). Hun
datums schuiven dan niet op. Kies dus een van twee:

- **Momentopname vóór het laden, `install`.** De momentopname bevat de tenant
  met apps en instellingen, zonder voorbeeldset. Elke nacht laadt de reset de
  set vers, met datums vanaf vandaag. De eerste handmatige reset is de
  gecontroleerde lading.
- **Momentopname na het laden, `reinstall`.** De reset verwijdert de set en
  laadt hem opnieuw. Dit leunt op `example-set:remove`.

## De gouden momentopname nemen

Dit doet een platform-admin, na een stand die klopt. De momentopname komt elke
nacht terug, dus wie hem neemt, legt vast wat de tenant voortaan is. Daarom:

- **Alleen platform-admin.** De AppProject `nextcloud-platform` weigert de rol
  `tenant-operator` de CronJob-acties (zoals create-job) op
  `nc-<tenant>-demo-reset`. Buiten Argo kan iedereen met `create jobs` in de
  namespace hem nog afvuren; geef dat recht dus niet weg.
- **Met je naam.** De Job eist de annotatie `demo-reset/requested-by` op de
  pod-template en schrijft hem in `manifest.json`. Zonder weigert hij.

```bash
NS=zuiddrecht-prod
WHO=ruben@conduction.nl
JOB="demo-reset-golden-$(date +%Y%m%d%H%M)"
kubectl create job -n "$NS" --from=cronjob/demo-reset-golden "$JOB" --dry-run=client -o json |
  jq --arg who "$WHO" '.spec.template.metadata.annotations["demo-reset/requested-by"] = $who' |
  kubectl create -f -
kubectl logs -n "$NS" -f "job/$JOB"
```

De tenant staat een paar minuten in onderhoudsmodus. De Job weigert als de
tenant al in onderhoud staat. Een nieuwe momentopname vervangt de vorige pas als
hij compleet is. Faalt de wissel zelf (de vorige is dan al ongeldig gemaakt en
weggegooid), dan is er geen momentopname meer; de nachtelijke reset stopt dan
zonder te wissen ("COMPLETE ontbreekt") tot je een nieuwe neemt.

## Wat er 's nachts gebeurt

1. Controles, voordat er iets verandert: precies één Nextcloud- en één
   Postgres-pod, allebei Ready, geen andere demo-reset-Job, geen
   onderhoudsmodus van iemand anders, een complete momentopname, dezelfde
   instanceid, dezelfde Nextcloud-versie, database en map van hetzelfde
   moment, geen S3 primary storage.
2. `/var/www/demo-reset/reset-in-progress` schrijven, onderhoudsmodus aan.
   Wachten tot een lopende `cron.php` klaar is. Die marker zegt een volgende
   run dat de onderhoudsmodus van een onderbroken reset is. Staat de tenant in
   onderhoud zonder marker (een upgrade, een beheerder), dan stopt de reset.
3. `nextcloud_demo_incoming` maken uit de gouden database.
4. Vanaf hier is het onomkeerbaar. Live database wordt `..._previous`,
   incoming wordt live, previous gaat weg.
5. Datamap leeg (behalve logs en hook-state), kopie terug. Apps die de live
   tenant anders had dan de momentopname, aan of uit zoals live.
6. php-fpm herladen. Per app die nieuwer is dan de momentopname
   `occ app:disable` en `occ app:enable`; nooit `occ upgrade`.
7. Onderhoudsmodus uit. `occ memcache:distributed:clear`.
8. Per set `occ openregister:example-set:install <set>`.
   Daarna, met `limitApps`, per app `occ app:enable --groups=<g> ... <app>` voor
   elke groep behalve `exceptGroups`. Een app die Nextcloud niet tot groepen
   laat beperken (spreed, photos, activity) gaat aan voor iedereen, met een
   WARN in de log; een app die niet geïnstalleerd is, wordt overgeslagen; bij
   elke andere fout gaat de app uit. Een falende set stopt de andere sets en
   deze stap niet; de Job faalt pas daarna.
9. Eindcontrole: `occ status` en `status.php` via de service.
   `/var/www/demo-reset/last-reset` krijgt tijd en momentopname-id.

## Controleren of het werkte

```bash
NS=zuiddrecht-prod
kubectl get cronjob -n "$NS" demo-reset          # LAST SCHEDULE, SUSPEND
kubectl get jobs -n "$NS" -l app.kubernetes.io/name=tenant-demo-reset
kubectl logs -n "$NS" job/<laatste-job>           # eindigt met "klaar"
kubectl exec -n "$NS" deploy/nextcloud -c nextcloud -- cat /var/www/demo-reset/last-reset
```

## Als het misgaat

| Waar het faalt | Wat je ziet | Wat je doet |
|---|---|---|
| Bij een controle (stap 1) | Job `Failed`; elke FOUT-regel van een reset vóór stap 4 eindigt op "Er is niets gewist.", en de log bevat geen "BLIJFT AAN". | De oorzaak staat in de FOUT-regel. De tenant draait door. |
| Vóór stap 4 | "onderhoudsmodus gaat weer uit" | Niets; de tenant draait door zoals hij was. Dat geldt ook als de Job wordt gestopt (deadline, eviction, drain): het script vangt SIGTERM en heeft 120 s om de onderhoudsmodus uit te zetten. Alleen een SIGKILL zonder SIGTERM laat hem aan; zet hem dan met de hand uit. |
| Ná stap 4 | "de onderhoudsmodus BLIJFT AAN" | Start de reset opnieuw, zie hieronder. De momentopname is niet aangeraakt. |
| Bij het laden van een set (stap 8) | Job `Failed`, tenant in de lucht op de momentopname | Lees de occ-uitvoer in de log. Datums staan op de momentopname tot de volgende run. |

Stopte een reset tussen de twee renames (stap 4), dan bestaat de live database
even niet en start `occ` niet. Een nieuwe reset-Job ziet dat aan de marker
`/var/www/demo-reset/reset-in-progress`: hij slaat de occ-controles over (die
deed de onderbroken run al), maakt de database opnieuw uit de momentopname en
gaat verder. Ontbreekt de live database zonder marker, dan doet de Job niets;
dat is geen stand die deze component maakt.

De reset met de hand starten:

```bash
JOB="demo-reset-handmatig-$(date +%Y%m%d%H%M)"
kubectl create job -n "$NS" --from=cronjob/demo-reset "$JOB"
kubectl logs -n "$NS" -f "job/$JOB"
```

Tijdsbudget: `activeDeadlineSeconds` is 3600. Het wachten op `cron.php` duurt
ten hoogste 15 minuten (180 pogingen van 5 s); de rest is de kopie van database
en datamap. Een demo-tenant past daar ruim in.

De Job herhaalt zichzelf niet (`backoffLimit: 0`). Een tweede poging direct na
een fout raakt meestal dezelfde fout.

## Na een incident

De momentopname is een herstelpunt dat elke nacht terugkomt. Alles wat erin
zat toen `demo-reset-golden` liep (een beheerdersaccount, een app-wachtwoord,
een OAuth2-client, een gewijzigde appconfig, een bestand in de datamap) staat
de volgende ochtend weer klaar. Opruimen in de live tenant helpt dus niet; de
reset zet het terug. En de reset gooit de database van gisteren direct na de
wissel weg, dus voor onderzoek is er hooguit een dag database.

Dit is ook geen beveiligingsreset: `config/` en `custom_apps/` gaan niet terug
(zie "Wat niet wordt teruggezet").

1. **Direct stilzetten**, nog vóór de volgende nacht:

   ```bash
   kubectl patch cronjob -n "$NS" demo-reset -p '{"spec":{"suspend":true}}'
   ```

   Zet daarna ook `paused: true` in het tenantbestand, anders zet Argo de
   suspend bij de volgende sync terug.
2. **Bewaar wat je nodig hebt** voor onderzoek: een dump van de live database
   en de logs, voordat iemand iets terugzet.
3. **Gooi de momentopname weg**: de map `/var/www/demo-reset/golden` en de
   database `<db>_demo_golden` (zie "Uitzetten en weghalen" voor de commando's).
4. **Neem een nieuwe** vanuit een stand waarvan je weet dat hij schoon is.

De golden-Job helpt daarbij: hij weigert een tenant met permanente
app-wachtwoorden (`oc_authtoken`, type 1) of OAuth2-clients, en schrijft de
leden van de groep `admin` in `manifest.json`. Elke reset zet die lijst in zijn
log, zodat een beheerder die er niet hoort meteen opvalt.

## Uitzetten en weghalen

Stilzetten: `paused: true` in het tenantbestand. De CronJob staat dan stil en de
momentopname blijft.

Weghalen: `enabled: false`, of het blok `components.demoReset` weghalen. De
Application `nc-<tenant>-demo-reset` valt dan weg, en omdat deze ApplicationSet
geen `preserveResourcesOnDeletion` heeft, haalt Argo de CronJobs, de rechten en
de ConfigMap mee weg. Er blijft geen CronJob achter die nog wist.

Wat Argo niet kent en dus laat staan, is de momentopname zelf: de map en de
databases. Behalve `<db>_demo_golden` kan een mislukte run `<db>_demo_incoming`
(een volle kopie) en `<db>_demo_previous` achterlaten. `<db>` is
`POSTGRES_DATABASE` van de Postgres-pod, meestal `nextcloud`. Die ruimt een mens
op. Het wachtwoord komt uit het bestand of uit de env, net als in het script:

```bash
NS=zuiddrecht-prod
kubectl get cronjob -n "$NS" -l app.kubernetes.io/name=tenant-demo-reset   # moet leeg zijn
kubectl exec -n "$NS" deploy/nextcloud -c nextcloud -- rm -rf /var/www/demo-reset

PSQL='PGPASSWORD="${POSTGRES_POSTGRES_PASSWORD:-$(cat "${POSTGRES_POSTGRES_PASSWORD_FILE}")}" exec psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U postgres -d postgres'

# Eerst kijken wat er staat. Bestaat de live database (nextcloud) NIET, stop dan:
# dan is _demo_previous de laatste kopie van de tenant (zie "Als het misgaat").
kubectl exec -i -n "$NS" nextcloud-postgresql-0 -c postgresql -- sh -c "$PSQL" <<'SQL'
SELECT datname FROM pg_database WHERE datname LIKE 'nextcloud%' ORDER BY 1;
SQL

kubectl exec -i -n "$NS" nextcloud-postgresql-0 -c postgresql -- sh -c "$PSQL" <<'SQL'
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_database WHERE datname = 'nextcloud_demo_golden') THEN
    EXECUTE 'ALTER DATABASE nextcloud_demo_golden WITH IS_TEMPLATE false';
  END IF;
END $$;
DROP DATABASE IF EXISTS nextcloud_demo_golden WITH (FORCE);
DROP DATABASE IF EXISTS nextcloud_demo_incoming WITH (FORCE);
DROP DATABASE IF EXISTS nextcloud_demo_previous WITH (FORCE);
SQL
```

## Voorwaarden op het cluster

- **De ApplicationSet moet er komen.** `argo/` heeft geen `automated`; een mens
  synct `nextcloud-platform-bootstrap` na de merge.
- **De ref.** De ApplicationSet leest de tenantbestanden van `release`, en de
  chart volgt dezelfde ref als de tenant (`release-accept` voor accept, `HEAD`
  voor wave 0). Een prod-tenant krijgt de reset dus pas als zowel de chart als
  het blok in zijn tenantbestand naar `release` gepromoveerd zijn, en een
  fix in de chart pas na de volgende promotie. Het blok aanzetten is een
  platformwijziging (zie "Aanzetten"), dus dat gaat niet vanzelf.
- **Het image `alpine/k8s:1.29.2`**, gepind op digest
  (`charts/tenant-demo-reset/values.yaml`), moet te pullen zijn. Het is
  hetzelfde image als de credential-refresh CronJob in cluster-infra. Een
  nieuwe versie is een nieuwe tag plus digest in die values.
- **Kubernetes 1.30 of nieuwer** voor de admission policy
  `nextcloud-platform/platform/demo-reset-admission` (ValidatingAdmissionPolicy
  v1). Die geeft de ServiceAccount `demo-reset` alleen aan pods van een Job van
  deze chart, met het gepinde image en het script als commando. Het is een eigen
  Application (`platform-demo-reset-admission`); op een ouder cluster faalt
  alleen die. Wijzig je image of digest in de chart, dan ook in die policy (de
  tests toetsen dat ze gelijk zijn).
- **Een CNI die NetworkPolicies afdwingt.** De chart levert
  `demo-reset-egress`: de Job-pods mogen alleen DNS, de API-server (443, 6443)
  en de Nextcloud-pods bereiken.
- **De AppProject `nextcloud-platform`** staat Role en RoleBinding al toe
  (sinds 2026-08-07) en CronJob via `batch`. Geen wijziging nodig.
- **Ruimte in Postgres.** Tijdens een reset en tijdens het nemen van een
  momentopname staan er drie kopieën van de database: gouden, live en
  incoming. De PVC is 8Gi. De kopie gebruikt `STRATEGY FILE_COPY`, zodat hij
  niet ook nog door de WAL gaat.
- **Ruimte op de Nextcloud-PVC.** Normaal staat de datamap er twee keer op
  (live en de momentopname). Tijdens het nemen van een momentopname drie keer:
  live, de vorige momentopname en de nieuwe. Beide Jobs meten vooraf (`du`
  tegen `df`, en `pg_database_size` tegen `df` in de Postgres-pod) en stoppen
  met 10% marge te weinig vóór de onderhoudsmodus. Een mislukte kopie wordt
  opgeruimd.

## Grenzen

- Alleen `dbType: postgres`. De momentopname is een Postgres-template.
- Alleen een lokale datamap. Een tenant met een S3 primary objectstore
  (`canary-overrides.yaml`) stopt de reset voordat er iets gewist is. Met S3 zou
  een teruggezette database naar objecten wijzen die er niet meer zijn.
- Eén Nextcloud-pod. `replicaCount: 1` in prod; bij twee stopt de reset.
- Ingelogde bezoekers zijn na de reset uitgelogd. Hun inlogtokens stonden in de
  database, en die is teruggezet.

## Waarom zo, en niet anders

| Alternatief | Waarom niet |
|---|---|
| CNPG-backup en restore naar een tijdstip | Tenants draaien op de Bitnami-Postgres van de Nextcloud-chart, niet op CNPG. Zie `CNPG-MIGRATIE.md`. |
| `pg_dump` en `pg_restore` van een gouden dump | Werkt, maar trager, en de dump moet ergens staan. Een template-database is een bestandskopie op dezelfde server. |
| VolumeSnapshot van de PVC's | Er is geen werkende VolumeSnapshotClass (`CNPG-MIGRATIE.md` §4). En het terugzetten vraagt de PVC weg te halen, met Argo-drift als gevolg. |
| Een gouden prefix in S3 terugkopiëren | De bestanden van een gewone tenant staan niet in S3 maar op de PVC. |
