### Toegevoegd — 2026-12-28 (Nextcloud Office per tenant)

Nieuwe opt-in component `tenant.components.documentServer` met
`mode: dedicated`: een eigen Collabora Online-server (CODE, Nextcloud Office)
naast de tenant, met de app `richdocuments`.

- Nieuwe chart `charts/tenant-document-server`: Deployment `collabora`
  (`docker.io/collabora/code:26.04.7.1.1` op digest, `strategy: Recreate`),
  zonder capabilities en als niet-root, probes op `/`, `ephemeral-storage` en
  een `/tmp` met `sizeLimit`, Service op 9980, Ingress op
  `office.<tenant-host>` met Let's Encrypt, de ConfigMap `richdocuments-wopi`
  met `wopi_allowlist`, en de Ingress `richdocuments-wopi-deny` die het
  publieke WOPI-pad van de Nextcloud dichtzet.
- Nieuwe ApplicationSet `nextcloud-tenant-document-server`: een matrix van
  Argo's cluster-Secret voor in-cluster (label
  `nextcloud.platform/document-server`) en de tenantbestanden, met een
  post-selector op `enabled` en `retry`. De allowlist komt uit de annotatie
  `nextcloud.platform/pod-cidrs` op die Secret; er staat geen clusteradres in
  de repo. Zonder annotatie rendert de chart niet, ook niet als de Secret
  helemaal geen annotaties heeft; de rest van de ApplicationSet blijft dan
  werken. Een tenantbestand kan die annotatie niet zelf meegeven:
  `validate-values.sh` weigert in elk tenantbestand de top-level sleutels die
  in de matrix een param van de cluster-Secret kunnen overschrijven of
  aanvullen (`metadata`, `name`, `nameNormalized`, `server`, `project`,
  `values`, `demoTenant`, `reason`, `path`, `allowlist`). De WOPI-Ingress
  krijgt de ingress-klasse van de Nextcloud-Ingress; alleen `nginx` rendert
  (chart en validator), omdat de deny alleen daar getest is. Een `ingress`
  die geen map is, weigert de validator en breekt de ApplicationSet niet.
- `nextcloud-tenants`: alleen voor zo'n tenant vier env-vars voor de hook en
  het interne trusted domain. Alle bestaande tenants renderen byte-gelijk.
- Conduction-apps-hook (`values/common.yaml`): zet met
  `occ config:app:set richdocuments` `wopi_allowlist`, `wopi_url`,
  `public_wopi_url`, `wopi_callback_url` en
  `disable_certificate_verification=no`, en voegt het interne trusted domain
  toe, alleen op basis van een gelezen `trusted_domains` (faalt `occ` of
  geeft het geen lijst, dan een ERROR en niets geschreven). Alle waarden
  worden eerst gecontroleerd (allowlist /8 tot en met /32, octetten 0 tot en
  met 255 zonder voorloopnul, eerste octet niet 0, nergens witruimte, ook
  geen newline; publieke URL `https://`). Bij uitzetten ruimt de hook de
  sleutels en het trusted domain op, ook na een run die nooit slaagde (een
  markerbestand in `data/`), en zet hij `richdocuments` uit als die ook uit
  de applijst ging.
- `validate-values.sh` controleert de sleutel (richdocuments verplicht,
  Nextcloud 31 t/m 35, image-tag met digest, resources, botsende
  office-hosts, een eigen host op een eigen domein). Nieuwe suite
  `nextcloud-platform/tests/run-document-server-tests.sh`, gedraaid door
  `scripts/verify.sh`; de vergelijking met `main` (`DOCSERVER_PARITY=1`)
  alleen zolang `main` de chart nog niet heeft.
- Docs: `docs/DOCUMENT-SERVER.md` (met "Waarom zo" en "Gemeten"), sectie in
  `docs/ADDING-TENANT.md`.

Platformwijziging (ApplicationSet, hook in `values/common.yaml`): mergen ma tot
do na 17:00. Eerst promoveren naar `release`, dan
`nextcloud-platform-bootstrap` handmatig syncen. Het platform zet eenmalig het
label en de annotatie op de cluster-Secret, eerst de annotatie: de hele
podrange van de shoot, niet de /24's per node. Niet op een cluster gedraaid.
