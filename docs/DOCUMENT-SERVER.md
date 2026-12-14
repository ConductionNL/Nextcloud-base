---
last_reviewed: 2026-12-14
owner: info@conduction.nl
---

# Nextcloud Office per tenant (Euro-Office)

Een tenant kan documenten in de browser bewerken met Nextcloud Office. Dat is
Euro-Office, een fork van ONLYOFFICE, met de Nextcloud-app `eurooffice` als
koppeling. Het staat uit tot een tenantbestand het aanzet.

## Aanzetten

```yaml
tenant:
  apps:
    enabled:
      - eurooffice
  components:
    documentServer:
      enabled: true
      mode: dedicated
image:
  tag: "35.0.3-fpm"   # eurooffice 11.x vraagt Nextcloud 33 t/m 36; de vloot draait 32
```

Optioneel, alleen bij `mode: dedicated`:

| Sleutel | Default | Betekenis |
|---|---|---|
| `host` | `office.<tenant-host>` | hostnaam waarop de browser de editor laadt |
| `imageTag` | `v9.3.8` | tag van `ghcr.io/euro-office/documentserver`, met `v` |
| `resources` | requests 500m / 2Gi, limits 2 / 4Gi | wordt gemerged met de default |
| `storage` | data 1Gi, cache 5Gi, db 2Gi | ook `storageClass` en `logsSizeLimit` |

`validate-values.sh` weigert: `enabled` als tekst, een ontbrekende of onbekende
`mode`, `eurooffice` niet in `apps.enabled`, een Nextcloud-image buiten 33 t/m
36, een `imageTag` zonder `v`, een geheugenlimiet onder 4Gi en elke onbekende
sleutel.

## Wat er dan gebeurt

Twee ApplicationSets lezen dezelfde sleutel.

| Waar | Wat |
|---|---|
| `nextcloud-tenant-document-server` (nieuw, Application `nc-<tenant>-document-server`) | chart `charts/tenant-document-server`: StatefulSet `documentserver` (1 replica), Service `documentserver` (poort 80), Ingress op de office-host met een eigen Let's Encrypt-certificaat (HTTP-01), ExternalSecret `eurooffice-jwt` |
| `nextcloud-tenants` (bestaand) | `eurooffice.config.php` met de drie URL's, de Secret `eurooffice-jwt` als bestand gemount (optional), en `nextcloud.<namespace>.svc.cluster.local` als trusted domain |

De drie URL's:

| Instelling | Waarde | Wie gebruikt hem |
|---|---|---|
| `DocumentServerUrl` | `https://office.<tenant-host>/` | de browser |
| `DocumentServerInternalUrl` | `http://documentserver.<namespace>.svc.cluster.local/` | Nextcloud naar de server |
| `StorageUrl` | `http://nextcloud.<namespace>.svc.cluster.local:8080/` | de server naar Nextcloud (ophalen, opslaan) |

Omdat de server Nextcloud via een privé-adres bereikt, staat
`ALLOW_PRIVATE_IP_ADDRESS=true`. De app `eurooffice` zet zelf
`allow_local_address` op zijn verzoeken, dus Nextcloud hoeft
`allow_local_remote_servers` niet aan.

De JWT-sleutel genereert ESO één keer met de ClusterGenerator
`nextcloud-password` (32 tekens, `refreshInterval: "0"`, `deletionPolicy:
Retain`). Hij staat nooit in Git of in een ConfigMap.

Tenants zonder de sleutel renderen byte voor byte gelijk;
`BASE_REF=origin/main nextcloud-platform/tests/run-document-server-tests.sh`
toetst dat.

## De server zelf

- Het all-in-one image draait PostgreSQL, RabbitMQ, Redis, nginx en de
  converter in één container, als root (supervisord). Daarom één replica en
  een StatefulSet: nooit twee pods op dezelfde volumes.
- Drie PVC's: `/var/www/euro-office/Data` (runtime.json, gegenereerde sleutels:
  moet blijven), `/var/lib/euro-office/documentserver` (open documenten) en
  `/var/lib/postgresql` (edits die nog niet terug zijn). Logs op een emptyDir.
- Een lege PVC verbergt wat in het image staat (Docker kopieert, Kubernetes
  niet). Het initContainer `seed-volumes` kopieert de inhoud van het image één
  keer naar een leeg volume. Zonder die stap stopt de container meteen.
- Probes op `GET /healthcheck`. De eerste start duurt 2 tot 4 minuten (tot dan
  502); de startupProbe geeft 10 minuten.
- `preStop` draait `documentserver-prepare4shutdown.sh` (open documenten terug
  naar Nextcloud) en stopt daarna de gebundelde PostgreSQL. Grace period 600 s.
- Requests staan bewust aan, anders dan de Resource Policy voor bijzaken: dit
  is een interactieve dienst en reken op 4 GB geheugen per tenant.

## Een bestaande tenant

`trusted_domains` schrijft Nextcloud alleen bij de eerste installatie. Zet je
de server aan op een tenant die al draait, voeg dan het interne adres één keer
toe:

```bash
kubectl -n <tenant> exec deploy/nextcloud -c nextcloud -- \
  php occ config:system:set trusted_domains 9 --value=nextcloud.<tenant>.svc.cluster.local
```

Controleer daarna de koppeling:

```bash
kubectl -n <tenant> exec deploy/nextcloud -c nextcloud -- php occ eurooffice:documentserver --check
```

Waarden die een beheerder in de instellingen van de app opslaat, gaan voor de
systeemwaarden uit `eurooffice.config.php`. Laat die velden leeg.

## Uitzetten

`enabled: false` haalt de Application weg, maar door
`preserveResourcesOnDeletion: true` blijven de StatefulSet, de Ingress en de
PVC's staan. Opruimen doet een mens:

```bash
kubectl -n <tenant> delete statefulset,service,ingress documentserver
kubectl -n <tenant> delete pvc -l app.kubernetes.io/name=document-server
```

De Secret `eurooffice-jwt` blijft (Retain). Haal ook `eurooffice` uit
`apps.enabled`.

## Bekend en open

- eurooffice 11.0.7 registreert geen conversieprovider bij Nextcloud: geen
  PDF-conversie via de API van Nextcloud.
- Ascensio (ONLYOFFICE) betwist de licentie van de fork. Zie het besluit in
  de PR.
- De DNS-record voor de office-host komt van external-dns via de Ingress,
  zoals bij elke tenant-host. Niet op een cluster getest.
