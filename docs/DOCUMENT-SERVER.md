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
| `host` | `office.<tenant-host>` | hostnaam waarop de browser de editor laadt; verplicht voor een tenant op een eigen domein |
| `imageTag` | `26.04.7.1.1@sha256:4bd55e0c…` | tag van `docker.io/collabora/code` plus de digest van de manifest list |
| `resources` | requests 250m / 512Mi / 1Gi ephemeral-storage, limits 2 / 2Gi / 4Gi | wordt gemerged met de default |

`validate-values.sh` weigert:

- `enabled` als tekst, een ontbrekende of onbekende `mode`, elke onbekende
  sleutel, en `tenant.components` dat geen map is;
- `richdocuments` niet in `apps.enabled`, `eurooffice` ernaast, een pin op
  `richdocuments`, een Nextcloud-image buiten 31 t/m 35;
- bij `shared`: `host`, `imageTag` of `resources`;
- een `imageTag` zonder digest; onder `resources.requests` en
  `resources.limits` alleen `cpu` (bv. `500m` of `2`), `memory` en
  `ephemeral-storage` (in `Mi` of `Gi`);
- een office-host die al de office-host van een andere tenant is, de
  Nextcloud-host van een tenant, of `office.demo.commonground.nu`; een tenant
  op een eigen domein zonder expliciete `host`;
- de component samen met `tenant.gateway.nextcloud: true`, of met een
  `ingress.className` anders dan `nginx` (zie "Het publieke WOPI-pad");
- een top-level `ingress` die geen map is (voor elke tenant).

Die vormcontroles draaien ook bij `enabled: false`. Staat `richdocuments` in
`apps.enabled` zonder de component, of met `enabled: false`, dan geeft de
validator een waarschuwing.

## Wat er dan gebeurt

Twee ApplicationSets lezen dezelfde sleutel.

| Waar | Wat |
|---|---|
| `nextcloud-tenant-document-server` (Application `nc-<tenant>-document-server`) | chart `charts/tenant-document-server`: Deployment `collabora` (1 replica), Service `collabora` (poort 9980), Ingress op de office-host met een eigen Let's Encrypt-certificaat (HTTP-01), ConfigMap `richdocuments-wopi` met `wopi_allowlist`, en de Ingress `richdocuments-wopi-deny` op de Nextcloud-host |
| `nextcloud-tenants` (bestaand) | vier env-vars voor de hook, en `nextcloud.<namespace>.svc.cluster.local` als trusted domain bij een eerste installatie |

De conduction-apps-hook (`values/common.yaml`) installeert `richdocuments`,
voegt het interne adres `nextcloud.<namespace>.svc.cluster.local` toe aan
`trusted_domains` (op de eerste vrije index, alleen als het er nog niet
staat; dus ook voor een tenant die al draaide) en zet daarna met
`occ config:app:set richdocuments`:

| App-config | Waarde | Wie gebruikt hem |
|---|---|---|
| `wopi_allowlist` | uit de ConfigMap, zie "De allowlist" | Nextcloud: alleen deze adressen mogen de WOPI-endpoints aanroepen |
| `wopi_url` | `http://collabora.<namespace>.svc.cluster.local:9980` | Nextcloud naar Collabora (discovery, conversie) |
| `public_wopi_url` | `https://office.<tenant-host>` | de browser; ook de CSP van Nextcloud |
| `wopi_callback_url` | `http://nextcloud.<namespace>.svc.cluster.local:8080` | Collabora naar Nextcloud (ophalen, opslaan) |
| `disable_certificate_verification` | `no` | blijft uit |

Het interne adres schrijft hij alleen op basis van een gelezen lijst: faalt
`occ config:system:get trusted_domains`, of geeft het iets anders dan een
JSON-lijst of -map van hosts (bijvoorbeeld een PHP-melding ervoor), of geen
enkele entry, dan logt hij een ERROR en schrijft hij niets. Een
geïnstalleerde Nextcloud heeft altijd minstens de publieke host op index 0;
zonder gelezen lijst zou de volgende vrije index 0 zijn, en dan zou de hook
die publieke host overschrijven.

Eerst controleert de hook alle vier. Ontbreekt er een, is een entry van de
allowlist geen IPv4-CIDR van /8 tot en met /32 (met octetten tot en met 255,
zonder voorloopnul in een octet of de prefix, niet beginnend met 0, zonder
witruimte (ook geen newline) of lege entries), of is `public_wopi_url` geen `https://`,
dan logt hij een ERROR, zet hij niets en probeert hij het bij de volgende
start opnieuw. Daarna zet hij de sleutels een voor een, de allowlist eerst.
Faalt een `occ`-aanroep halverwege, dan blijven de sleutels ervoor staan, wordt
de state niet geschreven en zet de volgende start ze allemaal opnieuw. De
waarden staan in de state-sleutel van de hook: een andere waarde laat hem
opnieuw draaien. Een beheerder die ze in de app wijzigt, wordt pas
overschreven als de waarden in git veranderen.

Tenants zonder de sleutel renderen byte voor byte gelijk aan `main`.
`run-document-server-tests.sh` toetst dat met `DOCSERVER_PARITY=1
BASE_REF=origin/main`. Het is een eenmalige meting voor de PR die de sleutel
invoert: `scripts/verify.sh` zet beide alleen zolang `origin/main` de chart
`charts/tenant-document-server` nog niet heeft, dus in de CI van die PR wel en
daarna niet meer. Een latere PR die het values-blok van `nextcloud-tenants`
voor alle tenants verandert, faalt er dan niet op.

## De allowlist (platform, per cluster)

Collabora roept Nextcloud aan vanaf het adres van zijn pod. Dat adres staat
niet vast en hangt van het cluster af. Er staat geen clusteradres in deze
repo: de ApplicationSet `nextcloud-tenant-document-server` leest het pod-netwerk
uit een annotatie op Argo's cluster-Secret voor `in-cluster`, met een
`clusters`-generator in een matrix met de tenantbestanden. #229 (nachtelijke
herbouw, in review) volgt hetzelfde patroon op dezelfde Secret, met
`nextcloud.platform/apiserver-cidrs`.

Eenmalig, door het platform, op het cluster. Kijk eerst of er al een
cluster-Secret voor `in-cluster` is, zodat je hem niet overschrijft:

```bash
kubectl -n argocd get secret -l argocd.argoproj.io/secret-type=cluster
```

Bestaat hij, zet dan eerst de annotatie en daarna het label erop. Andersom
staat er even een gelabelde Secret zonder annotatie, en dan staan de
Applications `nc-<tenant>-document-server` voor die tijd op fout (de chart
weigert een lege allowlist):

```bash
kubectl -n argocd annotate secret <naam-van-de-secret> \
  nextcloud.platform/pod-cidrs="<pod-CIDR>[,<pod-CIDR>]"
kubectl -n argocd label secret <naam-van-de-secret> nextcloud.platform/document-server=true
```

Zet het label op die ene Secret en op geen andere: de Application gaat altijd
naar `https://kubernetes.default.svc`, dus de adressen moeten die van dit
cluster zijn. Met twee gelabelde Secrets geeft de matrix elke tenant twee keer
onder dezelfde naam `nc-<tenant>-document-server`; dan faalt de
ApplicationSet, of komen de pod-netwerken van het andere cluster hier terecht.

Bestaat hij niet, maak hem dan zo:

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: in-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    nextcloud.platform/document-server: "true"
  annotations:
    nextcloud.platform/pod-cidrs: "<pod-CIDR>[,<pod-CIDR>]"
stringData:
  name: in-cluster
  server: https://kubernetes.default.svc
```

De waarde: de IPv4-CIDR's van het pod-netwerk, gescheiden door een komma,
zonder spaties. Neem de hele podrange van de shoot, niet de /24's per node uit
`spec.podCIDRs`:

```bash
kubectl get cm -n kube-system shoot-info -o jsonpath='{.data.podNetwork}'
```

De /24's per node wisselen zodra Gardener nodes vervangt of de autoscaler er
een toevoegt, en een Collabora-pod op zo'n nieuwe node valt dan buiten de
allowlist. Elke entry /8 tot en met /32, zonder voorloopnul in een octet of de
prefix, eerste octet niet 0.

Het faalt dicht:

- **Geen Secret of geen label:** de matrix levert niets op, dus geen
  `nc-<tenant>-document-server`. Nextcloud start gewoon; de hook logt een
  ERROR omdat de allowlist ontbreekt en zet Office niet aan.
- **Geen of een lege annotatie:** de lijst wordt `[]` en de chart weigert te
  renderen. De Application staat dan zichtbaar op fout in Argo. Dat geldt ook
  als de Secret helemaal geen annotaties heeft: de clusters-generator laat
  `.metadata.annotations` dan weg (argo-cd v3.4.6), en de template begint
  daarom met een lege map (`default dict`), zodat `index` nooit op nil draait
  en de rest van de ApplicationSet blijft werken.
- **Een tenantbestand dat zelf een annotatie meegeeft:** `validate-values.sh`
  weigert in elk tenantbestand de top-level sleutels die in de matrix een
  param van de cluster-Secret kunnen overschrijven of aanvullen (`metadata`,
  `name`, `nameNormalized`, `server`, `project`, `values`, en `demoTenant`,
  `reason`, `path`, `allowlist`). Zie [Waarom zo](#waarom-zo).
- **Een foute entry** (witruimte, octet boven 255, een voorloopnul zoals
  `0192.0.2.0/24`, prefix korter dan /8, geen IPv4): de chart weigert te
  renderen, en de hook zou hem ook weigeren (die weigert elke witruimte in de
  hele waarde, ook een newline, voor hij splitst). Een voorloopnul is dubbelzinnig,
  omdat sommige parsers hem als octaal lezen.

Nextcloud krijgt de allowlist als env uit de ConfigMap
(`configMapKeyRef`, `optional: true`, zodat Nextcloud ook zonder de ConfigMap
start). Env leest een container alleen bij zijn start. Herstart Nextcloud
daarom als vaste stap na de eerste sync van `nc-<tenant>-document-server` en
na elke wijziging van de annotatie:

```bash
kubectl -n <tenant> rollout restart deploy/nextcloud
```

Tot die herstart werkt Office niet (eerste keer) of geldt de oude allowlist
(na een wijziging). De hook logt een ERROR in de containerlog zolang de
allowlist ontbreekt.

## Het publieke WOPI-pad

Collabora roept Nextcloud alleen via het interne adres aan
(`wopi_callback_url`), nooit via de publieke host. De chart zet daarom op de
Nextcloud-host van elke tenant met de component `/apps/richdocuments/wopi` en
`/index.php/apps/richdocuments/wopi` dicht: een Ingress
`richdocuments-wopi-deny` voor die paden (pathType `Prefix`), met als backend
een Service zonder pods. ingress-nginx kiest bij Ingresses voor dezelfde host
het langste passende pad, dus die paden gaan voor op `/` van de
Nextcloud-Ingress, en het verzoek eindigt op een 503 van ingress-nginx in
plaats van bij Nextcloud. Er zijn geen snippet-annotaties voor nodig.

Daarmee is de vraag of een `X-Forwarded-For` van buiten een adres in de
allowlist kan laten lijken niet meer relevant voor WOPI: van buiten komt
niemand bij de WOPI-endpoints. De allowlist scheidt alleen nog verkeer binnen
het cluster, en het access token per bestand blijft de eerste grens. Dat geldt
voor `dedicated` en `shared` allebei.

Wat het kost: de browser zelf roept het WOPI-pad niet nodig aan
(`richdocuments` 12.0.4 heeft een `unlockFile` in `src/document.js` die het
doet, maar die endpoints vragen al een adres uit de allowlist). Federatief
bewerken, waarbij de Collabora van een andere Nextcloud deze tenant via de
publieke host aanroept, werkt hierdoor niet.

Dit hangt van twee dingen af:

- **Dezelfde controller als de Nextcloud-Ingress.** De ApplicationSet zet de
  klasse van de WOPI-Ingress op `ingress.className` uit het tenantbestand als
  dat er een geeft, en anders geldt de chart-default. De suite eist dat die
  default gelijk is aan `ingress.className` in `values/common.yaml`, en dat
  geen env-, db- of canary-bestand een andere zet. Verandert de klasse in
  `values/common.yaml`, dan faalt de suite tot de chart-default meeverandert;
  zet een tenant hem zelf, dan neemt de ApplicationSet hem over. Een
  `ingress` in een tenantbestand moet een map zijn: de validator weigert iets
  anders, en de ApplicationSet maakt er een lege map van, zodat één fout
  bestand de andere tenants niet stillegt.
- **Een 503 voor een Service zonder endpoints.** ingress-nginx doet dat. Een
  andere controller hoeft dat niet: de Kubernetes Ingress-provider van Traefik
  slaat een backend zonder endpoints over tenzij `allowEmptyServices: true`
  aan staat, en dan valt het pad door naar `/` van Nextcloud (zo bekend uit
  de review, niet nagelezen in de broncode van Traefik en niet gemeten). De
  deny faalt daar dus open.

Daarom faalt het dicht: alleen `nginx` mag. De chart weigert te renderen met
een andere `documentServer.ingress.className`, en de validator weigert een
tenant met `documentServer` en een andere `ingress.className`. De
Application staat dan op fout in plaats van groen met een open WOPI-pad. Ook
de Collabora-Ingress leunt op ingress-nginx (`upstream-hash-by`, de
websocket-timeouts). Een andere controller komt er pas bij met een geteste
deny voor die controller: `allowEmptyServices: true` of een expliciete
deny-middleware op deze paden.

Grens: dit staat op de Ingress. Een tenant achter de Gateway API-route
(`tenant.gateway.nextcloud: true`) zou het pad open laten; de validator
weigert die combinatie tot de route dezelfde regel heeft.

## De server zelf

- Distroless image, entrypoint `coolwsd --use-env-vars`. Configuratie via
  env (`server_name`, `aliasgroupN`, `content_security_policy`) en via `args`
  (`--o:`-opties). `extra_params` leest coolwsd volgens de Collabora-docs niet
  uit de omgeving.
- TLS eindigt op de Ingress: `--o:ssl.enable=false --o:ssl.termination=true`.
- Geen admin console: `--o:admin_console.enable=false`, en er staan geen
  `username` en `password`.
- Alleen de Nextclouds in `wopiHosts`: `--o:storage.wopi.alias_groups[@mode]=groups`
  en per Nextcloud een `aliasgroupN` met het interne adres (waarlangs Collabora
  terugbelt) en de publieke host als alias, beide zonder regex-escapes.
  coolwsd escapet de punten zelf en vergelijkt host en poort letterlijk
  (gemeten). Zonder `wopiHosts` weigert de server elke WOPISrc (gemeten).
  `content_security_policy` zet `frame-ancestors` op de publieke hosts, omdat
  de pagina in de browser daar staat en niet op het interne adres.
- Externe data in een document (`net.lok_allow`, bv. `=WEBSERVICE()` of een
  afbeelding via een URL): niet gezet, het image heeft een lege sectie. Een
  document mag dan alleen data halen bij de hosts en aliassen van de alias
  groups en bij de host waar het vandaan komt; geen privé-ranges (volgens
  `coolwsd.xml` en de startlog; niet gemeten met een document).
  Bij `dedicated` is dat de eigen Nextcloud (intern en publiek), bij `shared`
  de Nextcloud van elke demo-tenant in `wopiHosts`.
- Geen database, geen PVC: open documenten staan in de schrijflaag van de
  container en gaan terug naar Nextcloud. Bij SIGTERM schrijft coolwsd ze terug
  (grace period 60 s). `ephemeral-storage` begrenst die schrijflaag plus `/tmp`
  (een `emptyDir` met `sizeLimit` 1Gi); boven de limit zet de kubelet de pod
  eruit.
- `strategy: Recreate`, één replica: bij een update stopt de oude pod eerst en
  start de nieuwe daarna. Een update is elke wijziging van de pod-template,
  ook van `wopiHosts`: de alias groups staan als env in de pod. Er draaien nooit twee pods met hetzelfde document
  open; de prijs is een korte pauze zonder editor. `upstream-hash-by:
  $arg_WOPISrc` op de Ingress telt pas als er ooit meer replica's komen.
  Websockets gaan door ingress-nginx; de timeouts staan op een uur.
- Probes: startup, readiness en liveness op `/`, zoals de Helm-chart van
  Collabora zelf. `/livez` en `/readyz` bestaan ook in 26.04.7.1.1 (gemeten:
  200 `ok`), maar wat ze anders doen dan `/` is niet gemeten.
- Draait als gebruiker 1001, `runAsNonRoot`, geen capabilities, geen privilege
  escalation, seccomp `RuntimeDefault`. Wat coolwsd dan doet, gemeten:
  - Zijn voorkeur, een chroot-jail per document, lukt niet: `coolforkit-caps`
    start alleen met `CAP_CHOWN`, `CAP_FOWNER` en `CAP_SYS_CHROOT`, en de
    variant met user namespaces (`coolforkit-ns`) krijgt van de seccomp-default
    geen `unshare`.
  - Daarom de "fallback jail": elk document in een eigen kit-proces dat zich
    met Landlock afsluit (`Landlock jail successfully created`, ABI 3: alleen
    het bestandssysteem, geen netwerkregels), zonder chroot en zonder eigen
    mount namespace.
  - Zonder Landlock in de node-kernel is er geen jail: coolwsd stopt met
    `Forced Exit with code: 70` en de pod herstart in een lus. Er is geen
    modus zonder isolatie.

  Controle op het cluster:
  `kubectl -n <ns> logs deploy/collabora | grep -e "Landlock available as a fallback jail" -e "Landlock jail successfully created"`.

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
| server | Application `demo-office` (`argo/apps/demo-office.yaml`), namespace `platform-demo`, host `office.demo.commonground.nu`, zelfde chart |
| values van de server, met `wopiHosts` | `charts/tenant-document-server/values-demo-office.yaml`: één regel per shared tenant (namespace en host) |
| per demo-tenant | Application `nc-<tenant>-document-server` met alleen de ConfigMap `richdocuments-wopi` en de Ingress `richdocuments-wopi-deny` |
| Nextcloud | dezelfde vier waarden, met de host en het interne adres van de demo-server; `wopi_callback_url` blijft de eigen Nextcloud |

Een demo-tenant erbij is twee wijzigingen in één PR: het tenantbestand en een
regel in `wopiHosts` in `values-demo-office.yaml`, achteraan. Elke wijziging
van `wopiHosts` (erbij, eraf, andere volgorde) verandert de env van de pod, en
door `Recreate` herstart dan de gedeelde server: open documenten van alle
demo's sluiten en coolwsd schrijft ze bij het stoppen terug. Doe het dus niet
tijdens een demo. `aliasgroupN` volgt de volgorde in het bestand; de suite
vergelijkt in die volgorde.
`run-document-server-tests.sh` eist dat `wopiHosts` precies de tenants met
`mode: shared` noemt, met hun eigen host. `host`, `imageTag` en `resources`
gelden niet bij `shared`; de validator weigert ze.

Zo'n PR is geen tenant-PR: `values-demo-office.yaml` staat buiten
`values/tenants/`, dus `classify-change.sh` maakt er `platform` van, met het
merge-venster dat daarbij hoort. Een handmatige sync van
`nextcloud-platform-bootstrap` is niet nodig: de Application `demo-office`
leest zijn values van `release`. Een shared tenant moet daarom zelf ook op
`release` staan (niet wave 0, die volgt `HEAD`, en niet `environment:
accept`, die volgt `release-accept`); de validator weigert `mode: shared`
anders. Dan gaan het tenantbestand en zijn regel in `wopiHosts` live bij
dezelfde promotie. Voor een tenant op een andere revisie zou Nextcloud een
promotie eerder naar de demo-server wijzen dan zijn alias group er staat, en
bij verwijderen zou de server hem een promotie te lang vertrouwen. Zo'n
tenant krijgt `dedicated`.

De Application `demo-office` zelf komt er één keer bij met een handmatige sync
van `nextcloud-platform-bootstrap` (die leest `argo/` van `HEAD`). Tot de
chart op `release` staat geeft hij een ComparisonError. Volgorde: eerst
promoveren naar `release`, dan bootstrap syncen.

De namespace `platform-demo` krijgt geen label `app.kubernetes.io/part-of:
nextcloud-platform`: dat label laten de NetworkPolicies van Redis en PgBouncer
toe, en Collabora heeft geen van beide nodig.

**Wat een demo-tenant inlevert ten opzichte van `dedicated`:**

- **Eén server voor alle demo's.** Er is geen gedeelde sleutel: welke
  Nextcloud de server mag gebruiken, staat in `wopiHosts` (alias groups), en
  een document openen kan alleen met een access token dat de eigen Nextcloud
  uitgeeft. Wel draaien de documenten van alle demo's in dezelfde coolwsd,
  elk in een eigen kit-proces met een Landlock-jail (zie "De server zelf"),
  niet in een eigen namespace of chroot.
- **Een document kan de andere demo-Nextclouds aanroepen.** Externe data mag
  van elke host in de alias groups komen (`net.lok_allow`, volgens
  `coolwsd.xml` en de startlog; niet gemeten met een document), dus een
  document uit de ene demo kan adressen op de Nextcloud van een andere demo
  laten ophalen, zonder inlog. Andere adressen in het cluster volgens diezelfde
  bronnen niet.
- **De allowlist is breed.** Het pod-netwerk staat in `wopi_allowlist` van elke
  demo-Nextcloud, dus ook andere pods in het cluster passeren die grens; het
  access token blijft nodig. Van buiten is het WOPI-pad dicht.
- **Gedeelde storing en gedeelde last.** Valt de server om of loopt hij vol,
  dan zijn alle demo's tegelijk zonder Office. Eén drukke demo vertraagt de
  rest. Een update raakt ze allemaal tegelijk.
- **Eén host.** De editor laadt van `office.demo.commonground.nu`, niet van
  het eigen domein van de demo.

Daarom nooit voor een klant-tenant.

## Waarom zo

- **Collabora Online.** De redenen die we hebben nagegaan: het image draait
  zonder root en zonder capabilities onder PSS restricted (gemeten: als 1001,
  `drop: [ALL]`, isolatie per document via Landlock); elk document draait in
  een eigen kit-proces; welke hosts de server vertrouwt, staat in de alias
  groups in plaats van in een gedeelde sleutel; Collabora levert zelf een
  Helm-chart (de probes komen daaruit, `upstream-hash-by` staat er als
  voorbeeld in); en
  `richdocuments` heeft releases voor elke Nextcloud van 31 t/m 35. De
  afweging: Microsoft OOXML-bestanden komen minder getrouw door dan in een
  editor die op OOXML gebouwd is. Besloten op 28 december 2026, in de review
  van deze PR.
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
- **Alias groups zonder regex-escapes.** Gemeten: coolwsd escapet de punten
  van een gewone host zelf en vergelijkt letterlijk; een alias die al `\.`
  bevat, leest hij niet meer als host en poort, en die matcht dan nooit.
- **De allowlist uit een annotatie op de cluster-Secret.** Een clusteradres
  hoort niet in deze publieke repo (review van #229). Een annotatie op de
  cluster-Secret is een plek die het platform één keer per cluster zet, die
  Argo zelf kan lezen, en die dicht faalt als hij ontbreekt. Alleen
  `nextcloud-tenant-document-server` krijgt de matrix: de allowlist heeft één
  consument, de ConfigMap. Dezelfde matrix in `nextcloud-tenants` zou de
  waarde direct in de pod-spec kunnen zetten (dan rolt Nextcloud vanzelf bij
  een wijziging), maar dan hangen alle ruim honderd tenant-Applications aan
  het label van één Secret: zonder dat label verdwijnen ze allemaal.
- **Geen top-level `metadata` en dergelijke in een tenantbestand.** Argo voegt
  de params van de twee kinderen van een matrix samen met mergo, met
  overschrijven en diep in geneste maps; het eerste kind wint. Hier is dat de
  clusters-generator, dus een annotatie die op de Secret staat, wint van het
  tenantbestand, behalve als hij leeg is: mergo `WithOverride` overschrijft
  niet met een nulwaarde, dus een lege `""` op de Secret laat de waarde uit
  het tenantbestand staan. Maar een annotatie die op de Secret ontbreekt, vult een
  tenantbestand met `metadata.annotations."nextcloud.platform/pod-cidrs"`
  gewoon aan, en dan komt de allowlist toch uit git (en is het een
  tenantwijziging voor `classify-change.sh`). Daarom weigert
  `nextcloud-platform/scripts/check-tenant-params.sh` die sleutels in elk
  tenantbestand, ook via een merge key, een eigen tag, een tweede document of
  een lijst. Die check draait twee keer: op de PR (via `validate-values.sh`,
  waar `validate_tenant_reserved_top_level_keys` hem aanroept), en vlak voor
  elke promotie naar `release` en `release-accept` op precies die commit
  (`--commit`, in `promote-tenant-changes.yaml` en `scheduled-merge.yaml`).
  De check op de PR is te omzeilen met een merge met bypass, die voor de
  promotie niet: weigert hij, dan schuift geen ref en opent de workflow een
  issue. #229 (in review) heeft hetzelfde script, voor een matrix waarin het
  tenantbestand het eerste kind is. Gelezen uit `matrix.go`
  en mergo, niet op het cluster gezien; welke versie van Argo draait,
  bevestigt het platform.
- **Env uit een optionele ConfigMap, en een vaste herstart.** Een verplichte
  ConfigMap zou Nextcloud niet laten starten zolang de allowlist ontbreekt;
  dat raakt de hele tenant voor een bijzaak. Een gemounte ConfigMap helpt
  niet, omdat de hook alleen bij de start draait. Optioneel plus een
  gedocumenteerde herstart houdt Nextcloud in de lucht en laat de hook luid
  falen zolang het niet klopt.
- **Het publieke WOPI-pad dicht, met een Service zonder pods.** De vraag of
  `X-Forwarded-For` de allowlist kan omzeilen hangt af van instellingen van
  ingress-nginx die niet in deze repo staan. Dichtzetten maakt het antwoord
  overbodig. Een Service zonder pods vraagt geen snippet-annotaties (die staan
  in recente versies van ingress-nginx standaard uit) en geen extra pod, zoals
  de nginx-deny van de Collabora-chart.
- **Recreate in plaats van RollingUpdate.** Met `maxSurge: 1` komt de nieuwe pod
  in de hash-ring van `upstream-hash-by` terwijl de oude nog documenten open
  heeft; dan bewerken twee coolwsd's hetzelfde bestand. Een korte pauze is
  beter dan dat.
- **Probes op `/`.** Dat gebruikt de Helm-chart van Collabora zelf. `/livez` en
  `/readyz` bestaan ook, maar wat ze verschillend doen, hebben we niet gemeten.
- **De values van de demo-server in de chartmap.** Een nieuwe demo-tenant op
  `release` gaat dan met dezelfde promotie live als zijn regel in `wopiHosts`,
  zonder handmatige bootstrap-sync. Dezelfde revisieregel voor `demo-office`
  als voor de tenants kan niet: één server bedient tenants op verschillende
  revisies. Daarom beperkt de validator `shared` tot tenants op `release`; geen
  bestaand tenantbestand gebruikt `shared`. Een PR blijft het `platform`, net als in `argo/`.
- **App-config via de install-hook.** `richdocuments` leest zijn instellingen
  uit de app-config, niet uit `config.php`, en het platform heeft nog geen
  mechanisme voor app-config per tenant. De hook draait al bij elke start, is
  idempotent via zijn state-bestand en heeft fixture-tests. Daarom zet hij ook
  het interne trusted domain (de chart schrijft trusted domains alleen bij de
  eerste installatie) en ruimt hij op als Office uitgaat.
- **Een eigen host verplicht op een eigen domein.** `office.<klantdomein>` vraagt
  een DNS-record en een CAA-record voor Let's Encrypt bij de klant. Een
  expliciete `host` maakt dat een bewuste keuze in plaats van een afgeleide.

## Uitzetten

Zet `enabled: false` (of haal de component weg). Bij de volgende start van
Nextcloud ziet de hook dat de Office-env weg is terwijl de vorige state hem
had, of terwijl het bestand `data/.conduction-apps-richdocuments` er staat.
Dat bestand schrijft de hook voor hij de eerste Office-instelling zet, met de
callback-URL erin, en hij haalt het weg na het opruimen. Zo ruimt hij ook op
na een run die halverwege faalde en dus nooit een state schreef. Dan:

- verwijdert hij de vijf sleutels uit de app-config van `richdocuments`;
- haalt hij `nextcloud.<namespace>.svc.cluster.local` uit `trusted_domains`;
- zet hij `richdocuments` uit als die ook uit `apps.enabled` is gehaald. Staat
  hij er nog in, dan blijft de app aan zonder server, met een WARNING in de
  log en een waarschuwing van de validator.

Haal dus ook `richdocuments` uit `apps.enabled`, en bij `shared` de regel uit
`wopiHosts` (dat herstart de gedeelde server, zie hierboven). Lukt een stap
niet, dan wordt de state niet geschreven en probeert de volgende start het
opnieuw. Kan `occ` `trusted_domains` niet als lijst geven, dan haalt de hook
niets weg en logt hij een ERROR.

De Application verdwijnt, maar door `preserveResourcesOnDeletion: true`
blijven de Deployment, de Services, de Ingresses en de ConfigMap staan.
Opruimen doet een mens:

```bash
kubectl -n <tenant> delete deployment,service,ingress collabora
kubectl -n <tenant> delete ingress,service richdocuments-wopi-deny
kubectl -n <tenant> delete configmap richdocuments-wopi
```

## Gemeten

Op 28 december 2026, op een laptop: Docker 29.1.3, kernel
6.6.87.2-microsoft-standard-WSL2, met de Docker-default voor seccomp (die lijkt
op `RuntimeDefault` van containerd, maar is niet dezelfde). Niet op een
cluster-node.

Herhalen: `nextcloud-platform/tests/manual/measure-collabora.sh` (met de hand,
niet in CI). Het script leest `coolwsd.xml` uit het image (`docker create` en
`docker cp`, het image heeft geen shell), start coolwsd zoals de chart, zet een
Docker-netwerk op met een nep-WOPI-host (`fake-wopi.php`, PHP onder de namen
hieronder), opent documenten over de websocket (`ws-load.py`: `coolclient 0.1`
en dan `load url=<WOPISrc>`), draait de probes met `curl` en start coolwsd
onder een seccomp-profiel dat `landlock_*` weigert. Op 29 december 2026 op
dezelfde laptop gedraaid; elke uitkomst hieronder kwam opnieuw zo uit, plus de
rij met de verkeerde poort. Het seccomp-profiel van het script is een
allow-profiel dat alleen `unshare` en `landlock_*` weigert, niet de
Docker-default met de landlock-regel erbij; met `SECCOMP_BASE=<json>` geef je
het een eigen basisprofiel.

**Image.** `docker.io/collabora/code:26.04.7.1.1@sha256:4bd55e0ce1d019bd491c661136c69eac51d8e2d0b273ce3d3da33f54f2fc798d`
(manifest list, amd64 en arm64). Entrypoint
`/usr/bin/coolwsd --use-env-vars --o:sys_template_path=… --o:stop_on_config_change=true`,
`USER 1001`. Gestart zoals de chart, zonder alias groups:

```bash
docker run -d --name nb227-cool-empty -p 19980:9980 --user 1001 --cap-drop ALL \
  --security-opt no-new-privileges -e server_name=office.example.org \
  docker.io/collabora/code:26.04.7.1.1@sha256:4bd55e0c… \
  --o:ssl.enable=false --o:ssl.termination=true --o:admin_console.enable=false \
  '--o:storage.wopi.alias_groups[@mode]=groups'
```

**Mode `groups` zonder groepen.** coolwsd logt bij de start:

```text
WRN  alias_groups mode is 'groups' but no <group> is defined; all WOPI hosts will be denied. Define at least one group, or use mode='first'.
```

Een document openen over de websocket (`/cool/<WOPISrc>/ws`, daarna
`load url=…`) met een willekeurige WOPISrc (`http://wopihost:18080/wopi/files/1`)
geeft `error: cmd=internal kind=unauthorized` en sluit met 1008; de log zegt
`No authorized hosts found matching the target host [wopihost] in config`, en
de nep-WOPI-host kreeg geen enkel verzoek. `cool.html` met dezelfde WOPISrc
geeft wel 200 (de pagina), maar haalt niets op. `coolwsd.xml` in het image
heeft onder `storage.wopi` geen `<host>`-entries, dus er is geen default om op
terug te vallen.

**Controle met een alias group, en hoe de host matcht.** Tweede container in
een Docker-netwerk met een nep-WOPI-host (PHP, beantwoordt CheckFileInfo) onder
de namen `wopi.host`, `wopihost`, `cloud.example.org`, `cloudxexample.org`,
`other.example.org` en `otherxexample.org`, en
`aliasgroup1=http://wopi.host:18080,http://cloud\.example\.org:18080,http://other.example.org:18080`.
coolwsd logt:

```text
Adding trusted WOPI host: [wopi\.host] on port 18080
Adding trusted WOPI host: [http://cloud\.example\.org:18080] on any port
Adding trusted WOPI host: [other\.example\.org] on port 18080
```

| WOPISrc-host | Uitkomst |
|---|---|
| `wopi.host` | geopend; de nep-host kreeg `GET /wopi/files/1` en `/contents` |
| `wopihost` | geweigerd (punt is geen wildcard) |
| `other.example.org` (alias zonder escapes) | geopend |
| `otherxexample.org` | geweigerd |
| `cloud.example.org` (alias met `\.`) | geweigerd: de hele tekst met schema werd de host |
| `cloudxexample.org` | geweigerd |
| `wopi.host` op poort 18081 in plaats van 18080 | geweigerd; de nep-host kreeg niets (29 december, met het script) |

Dus: coolwsd escapet de punten van een gewone host en alias zelf en vergelijkt
letterlijk, met de poort als die er staat. Een alias die al `\.` bevat, matcht
niet meer. De chart escapet daarom niets.

**`net.lok_allow`.** In `/etc/coolwsd/coolwsd.xml` is `<lok_allow>` aanwezig en
leeg (alleen een voorbeeld in commentaar). De beschrijving in die file: "If
this section is present but no host ends up allowed, every other host is
denied"; de hosts van de alias groups en hun aliassen worden toegevoegd, en de
host waar een document vandaan komt. Bij de start logt coolwsd per alias group
`Adding trusted LOK_ALLOW host: [wopi.host]` en `Adding trusted LOK_ALLOW
alias: [...]`; zonder alias groups geen enkele. Er staan geen privé-ranges in.
Niet gemeten met een echt document met `=WEBSERVICE()`.

**Probes.** Op de draaiende container: `/` geeft 200 `OK`, `/livez` en `/readyz`
geven 200 `ok`, `/hosting/discovery` 200. De Helm-chart van Collabora
(`kubernetes/helm/collabora-online/values.yaml`) gebruikt `/` voor alle drie de
probes. Het image zelf heeft als healthcheck `coolwsd --probe`.

**Isolatie.** Onder deze securityContext logt coolwsd:

```text
ERR  enterMountingNS, CLONE_NEWUSER unshare failed (EPERM: Operation not permitted)
ERR  creating usernamespace for mount user failed. Jails will be built by the coolforkit-caps helper instead, which starts only when it holds CAP_CHOWN, CAP_FOWNER and CAP_SYS_CHROOT …
INF  Landlock available as a fallback jail: true
WRN  The coolforkit-caps helper did not start. The next attempt uses a landlock jail.
INF  Using template [/opt/collaboraoffice] as install subpath directly, without chroot jail setup.
INF  Landlock jail successfully created.
```

Met een seccomp-profiel dat daarnaast `landlock_*` weigert (ENOSYS), dus een
kernel zonder Landlock nabootst:

```text
INF  Landlock available as a fallback jail: false
ERR  Failed to spawn '/usr/bin/coolforkit-caps' (EPERM: Operation not permitted)
FTL  Forced Exit with code: 70
```

De container stopte met exit code 70.

**richdocuments 12.0.4.** In `lib/Middleware/WOPIMiddleware.php`:
`isWOPIAllowed()` geeft `true` als `wopi_allowlist` de lege string is. Een lege
allowlist laat dus iedereen toe; daarom weigert de hook een lege of
onvolledige allowlist voor hij iets schrijft. Entries splitst hij op witruimte,
`,`, `;` en `|` en toetst hij met `IpUtils::checkIp` op het remote address. De
WOPI-routes zijn `wopi/files/{fileId}`, `wopi/settings` en
`wopi/template/{fileId}` onder `/apps/richdocuments/` (`FrontpageRoute` in
`lib/Controller/WopiController.php`).

Alles is na afloop opgeruimd: containers en image op naam en ID verwijderd.

## Bekend en open

- Niet op een cluster getest: Landlock op de nodes, de websockets door
  ingress-nginx, `frame-ancestors` met het interne terugbeladres, en de
  WOPI-Ingress naast de Nextcloud-Ingress.
- De matrix met de `clusters`-generator draait niet in de suite (die
  modelleert hem met Helm); controleer hem één keer met
  `argocd appset generate` na de merge.
- De DNS-record voor de office-host komt van external-dns via de Ingress,
  zoals bij elke tenant-host. Niet gecontroleerd. Voor een eigen domein van de
  klant: DNS en CAA bij de klant.
- Wisselt een tenant van namespace terwijl Office aan staat, dan blijft het
  oude interne trusted domain staan; de hook ruimt alleen op bij uitzetten.
- `trusted_proxies` in `values/common.yaml` noemt pod-netwerken van voor deze
  PR; dat is een aparte opruiming.
