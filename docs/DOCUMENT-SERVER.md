---
last_reviewed: 2026-12-28
owner: info@conduction.nl
---

# Nextcloud Office per tenant (Collabora Online)

Een tenant kan documenten in de browser bewerken met Nextcloud Office. Dat is
Collabora Online (CODE, image `collabora/code`), met de Nextcloud-app
`richdocuments` als koppeling. Het staat uit tot een tenantbestand het aanzet.

## Aanzetten

Twee smaken, de keuze staat expliciet in het tenantbestand:

| `mode` | Voor wie | Wat |
|---|---|---|
| `dedicated` | klant-tenants | eigen server in de namespace van de tenant, eigen host |
| `shared` | demo-tenants | de gedeelde demo-server, zie "Gedeeld voor demo-tenants" |

```yaml
tenant:
  apps:
    enabled:
      - richdocuments
  components:
    documentServer:
      enabled: true
      mode: dedicated
```

`richdocuments` komt ongepind uit de app store; Nextcloud installeert de
release die bij zijn eigen versie past. Die bestaat voor Nextcloud 31 t/m 35
(12.0.4 voor 35, 9.2.5 voor 32; gecontroleerd op 2026-12-28), dus de
vloot-default werkt ook.

Optioneel, alleen bij `mode: dedicated`:

| Sleutel | Default | Betekenis |
|---|---|---|
| `host` | `office.<tenant-host>` | hostnaam waarop de browser de editor laadt |
| `imageTag` | `26.04.7.1.1@sha256:4bd55e0c…` | tag van `docker.io/collabora/code` plus de digest van de manifest list |
| `resources` | requests 250m / 512Mi, limits 2 / 2Gi | wordt gemerged met de default |

`validate-values.sh` weigert: `enabled` als tekst, een ontbrekende of onbekende
`mode`, `richdocuments` niet in `apps.enabled`, `eurooffice` ernaast, een pin
op `richdocuments`, een Nextcloud-image buiten 31 t/m 35, een `imageTag`
zonder digest, geheugen zonder `Mi` of `Gi` en elke onbekende sleutel.

## Wat er dan gebeurt

Twee ApplicationSets lezen dezelfde sleutel.

| Waar | Wat |
|---|---|
| `nextcloud-tenant-document-server` (Application `nc-<tenant>-document-server`) | chart `charts/tenant-document-server`: Deployment `collabora` (1 replica), Service `collabora` (poort 9980), Ingress op de office-host met een eigen Let's Encrypt-certificaat (HTTP-01), ConfigMap `richdocuments-wopi` met `wopi_allowlist` |
| `nextcloud-tenants` (bestaand) | vier env-vars voor de hook, en `nextcloud.<namespace>.svc.cluster.local` als trusted domain |

De conduction-apps-hook (`values/common.yaml`) installeert `richdocuments` en
zet daarna met `occ config:app:set richdocuments`:

| App-config | Waarde | Wie gebruikt hem |
|---|---|---|
| `wopi_allowlist` | uit de ConfigMap, zie hieronder | Nextcloud: alleen deze adressen mogen de WOPI-endpoints aanroepen |
| `wopi_url` | `http://collabora.<namespace>.svc.cluster.local:9980` | Nextcloud naar Collabora (discovery, conversie) |
| `public_wopi_url` | `https://office.<tenant-host>` | de browser; ook de CSP van Nextcloud |
| `wopi_callback_url` | `http://nextcloud.<namespace>.svc.cluster.local:8080` | Collabora naar Nextcloud (ophalen, opslaan) |
| `disable_certificate_verification` | `no` | blijft uit |

Alle vier of niets: ontbreekt er een, of is de allowlist geen IPv4-CIDR of
`/0`, dan logt de hook een ERROR, zet hij niets en probeert hij het bij de
volgende start opnieuw. De waarden staan in de state-sleutel van de hook: een
andere waarde laat hem opnieuw draaien. Een beheerder die ze in de app wijzigt,
wordt pas overschreven als de waarden in git veranderen.

Tenants zonder de sleutel renderen byte voor byte gelijk;
`BASE_REF=origin/main nextcloud-platform/tests/run-document-server-tests.sh`
toetst dat.

## De allowlist (platform, per cluster)

Collabora roept Nextcloud aan vanaf het adres van zijn pod. Dat adres staat
niet vast en hangt van het cluster af, dus het staat niet in de tenantbestanden
maar in `charts/tenant-document-server/values.yaml`:

```yaml
wopiAllowlist:
  cidrs: []   # het pod-netwerk van het cluster, bv. ["100.96.0.0/11"]
```

Leeg, `0.0.0.0/0` of geen IPv4-CIDR: de chart rendert niet, dus elke
`nc-<tenant>-document-server` faalt zichtbaar in Argo tot het platform hem
invult. Nextcloud leest de ConfigMap als env bij de start van de container:
staat hij er nog niet, of verandert hij, herstart dan Nextcloud
(`kubectl -n <tenant> rollout restart deploy/nextcloud`).

De allowlist is de tweede grens; de eerste is het access token per bestand dat
Nextcloud uitgeeft. Hij leunt op het adres dat Nextcloud ziet. Omdat
`trusted_proxies` in `values/common.yaml` ook pod-netwerken noemt, telt
Nextcloud daar `X-Forwarded-For` mee. Niet getest of dat van buitenaf een
adres in de allowlist laat lijken.

## De server zelf

- Distroless image, entrypoint `coolwsd --use-env-vars`. Configuratie via
  env (`server_name`, `aliasgroupN`, `content_security_policy`) en via `args`
  (`--o:`-opties). `extra_params` leest coolwsd niet uit de omgeving.
- TLS eindigt op de Ingress: `--o:ssl.enable=false --o:ssl.termination=true`.
- Geen admin console: `--o:admin_console.enable=false`, en er staan geen
  `username` en `password`.
- Alleen de Nextclouds in `wopiHosts`: `--o:storage.wopi.alias_groups[@mode]=groups`
  en per Nextcloud een `aliasgroupN` met het interne adres (waarlangs Collabora
  terugbelt) en de publieke host als alias. Zonder `wopiHosts` vertrouwt de
  server niemand. `content_security_policy` zet `frame-ancestors` op de
  publieke hosts, omdat de pagina in de browser daar staat en niet op het
  interne adres.
- Geen database, geen PVC: open documenten staan in het geheugen en gaan terug
  naar Nextcloud. Bij SIGTERM schrijft coolwsd ze terug (grace period 60 s).
- Draait als gebruiker 1001, `runAsNonRoot`, geen capabilities, geen privilege
  escalation, seccomp `RuntimeDefault`. Collabora isoleert elk document dan
  met Landlock (vanaf 26.04.4.1). Heeft de node-kernel geen Landlock, dan stopt
  coolwsd (`Forced Exit with code: 70`) en herstart de pod. Controle:
  `kubectl -n <ns> logs deploy/collabora | grep -e "fallback jail" -e "jail successfully"`.
- Probes: startup en liveness op `/livez`, readiness op `/readyz`. `/readyz`
  faalt ook als de server vol zit; daarom niet als liveness.
- De Ingress houdt elk document bij één pod (`upstream-hash-by: $arg_WOPISrc`),
  ook als er tijdens een update kort twee draaien. Websockets gaan door
  ingress-nginx; de timeouts staan op een uur.

## Gedeeld voor demo-tenants (`mode: shared`)

Demo-tenants delen één server, om geheugen te sparen.

```yaml
tenant:
  apps:
    enabled:
      - richdocuments
  components:
    documentServer:
      enabled: true
      mode: shared
```

| Onderdeel | Waar |
|---|---|
| server | `argo/apps/platform-demo-office.yaml`, Application `platform-demo-office`, namespace `platform-demo`, host `office.demo.commonground.nu`, zelfde chart |
| welke Nextclouds hem mogen gebruiken | `wopiHosts` in die Application: één regel per shared tenant (namespace en host) |
| per demo-tenant | Application `nc-<tenant>-document-server` met alleen de ConfigMap `richdocuments-wopi` |
| Nextcloud | dezelfde vier waarden, met de host en het interne adres van de demo-server; `wopi_callback_url` blijft de eigen Nextcloud |

Een demo-tenant erbij is dus twee wijzigingen in één PR: het tenantbestand en
een regel in `wopiHosts`. `run-document-server-tests.sh` eist dat `wopiHosts`
precies de tenants met `mode: shared` noemt, met hun eigen host. `host`,
`imageTag` en `resources` gelden niet bij `shared`; de validator weigert ze.

**Wat een demo-tenant inlevert ten opzichte van `dedicated`:**

- **Eén server voor alle demo's.** Er is geen gedeelde sleutel: welke
  Nextcloud de server mag gebruiken, staat in `wopiHosts` (alias groups), en
  een document openen kan alleen met een access token dat de eigen Nextcloud
  uitgeeft. Wel draaien de documenten van alle demo's in dezelfde coolwsd,
  elk in een eigen proces met Landlock, niet in een eigen namespace.
- **De server bereikt elke gedeelde Nextcloud intern.** Een document mag
  externe data ophalen van de hosts in de alias groups (bv. `=WEBSERVICE()` of
  een afbeelding via een URL), dus een document uit de ene demo kan adressen
  op de Nextcloud van een andere demo laten ophalen, zonder inlog.
- **De allowlist is breed.** Het pod-netwerk staat in `wopi_allowlist` van elke
  demo-Nextcloud, dus ook andere pods in het cluster passeren die grens; het
  access token blijft nodig.
- **Gedeelde storing en gedeelde last.** Valt de server om of loopt hij vol,
  dan zijn alle demo's tegelijk zonder Office. Eén drukke demo vertraagt de
  rest. Een update raakt ze allemaal tegelijk.
- **Eén host.** De editor laadt van `office.demo.commonground.nu`, niet van
  het eigen domein van de demo.

Daarom nooit voor een klant-tenant.

## Waarom zo

- **Collabora Online, niet Euro-Office.** Collabora is op de meeste punten
  verder: een volwassen image dat als gewone gebruiker draait zonder
  capabilities, geen eigen database of message queue in de container, echte
  health-endpoints, documentisolatie per proces en een Nextcloud-app
  (`richdocuments`) met releases voor elke Nextcloud van 31 t/m 35. Euro-Office
  is alleen beter in Microsoft OOXML. Het was gekozen om Nextcloud GmbH
  tegemoet te komen, en dat weegt daar niet meer tegenop. Robert stelde
  Collabora voor; Ruben ging op 28 december akkoord.
- **CODE, gedeeld voor demo's.** CODE is de gratis editie van Collabora Online
  en genoeg voor demo-werkplekken zonder klantdata. Eén server voor alle demo's
  kost één keer geheugen in plaats van één keer per demo. Klant-tenants krijgen
  `dedicated`; of daar CODE of een betaalde editie draait, is een besluit per
  klant (de image-tag is per tenant in te stellen).
- **Alias groups en `wopi_allowlist`, geen gedeelde sleutel.** Collabora kent
  geen sleutel per Nextcloud. Een gedeelde sleutel zou elke demo-beheerder
  laten tekenen namens elke andere demo. Collabora beperkt zelf welke Nextclouds
  hem mogen gebruiken (alias groups), en elke Nextcloud beperkt welke adressen
  zijn WOPI-endpoints mogen aanroepen (`wopi_allowlist`). Zo staat er niets
  geheims in git of in een Secret dat tussen tenants gedeeld wordt.
- **App-config via de install-hook.** `richdocuments` leest zijn instellingen
  uit de app-config, niet uit `config.php`, en het platform heeft nog geen
  mechanisme voor app-config per tenant. De hook draait al bij elke start, is
  idempotent via zijn state-bestand en heeft fixture-tests; vier extra waarden
  daarin is de kleinste wijziging die te reviewen is.
- **De allowlist vult het platform in.** Het pod-netwerk is een eigenschap van
  het cluster, niet van een tenant, en staat nergens in deze repo. Wie het raadt,
  zet Nextcloud open of dicht zonder het te weten. Daarom een lege waarde die
  weigert te renderen tot iemand met toegang tot het cluster hem invult, zoals
  `apiServer.cidrs` bij de nachtelijke herbouw.

## Een bestaande tenant

`trusted_domains` schrijft Nextcloud alleen bij de eerste installatie. Zet je
de server aan op een tenant die al draait, voeg dan het interne adres één keer
toe:

```bash
kubectl -n <tenant> exec deploy/nextcloud -c nextcloud -- \
  php occ config:system:set trusted_domains 9 --value=nextcloud.<tenant>.svc.cluster.local
```

Controleer daarna de koppeling. `activate-config` zonder opties zet
`wopi_callback_url` terug op automatisch, dus geef hem mee:

```bash
kubectl -n <tenant> exec deploy/nextcloud -c nextcloud -- php occ richdocuments:activate-config \
  --callback-url=http://nextcloud.<tenant>.svc.cluster.local:8080
```

## Uitzetten

`enabled: false` haalt de Application weg, maar door
`preserveResourcesOnDeletion: true` blijven de Deployment, de Service, de
Ingress en de ConfigMap staan. Opruimen doet een mens:

```bash
kubectl -n <tenant> delete deployment,service,ingress collabora
kubectl -n <tenant> delete configmap richdocuments-wopi
```

Haal ook `richdocuments` uit `apps.enabled`, en bij `shared` de regel uit
`wopiHosts`.

## Bekend en open

- Niet op een cluster getest: Landlock op de nodes, de websockets door
  ingress-nginx, `frame-ancestors` met het interne terugbeladres.
- De DNS-record voor de office-host komt van external-dns via de Ingress,
  zoals bij elke tenant-host. Niet gecontroleerd.
