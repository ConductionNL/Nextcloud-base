### Gewijzigd: 2026-12-30 (tenantparams ook vlak voor elke promotie gecontroleerd)

De check op gereserveerde top-level sleutels in tenantbestanden draaide alleen
in `validate-values.sh` op de PR. Die check is te omzeilen: een merge met
bypass slaat hem over, en `promote-tenant-changes.yaml` promoveerde daarna
zonder iets te valideren. De check staat nu in een eigen script,
`nextcloud-platform/scripts/check-tenant-params.sh`, dat dicht faalt en alleen
yq en git nodig heeft. `validate-values.sh` roept het aan, dus er is één
definitie. `promote-tenant-changes.yaml` en `scheduled-merge.yaml` (in
`promote_to`) draaien het met `--commit <sha>` vlak voor elke push naar
`release` en `release-accept`, op alle tenantbestanden van de commit die ze
promoveren. Weigert het, dan schuift de ref niet, opent de workflow een issue
en blijft main zoals hij is.

Nieuwe suite `nextcloud-platform/tests/run-tenant-params-tests.sh`, ook in `scripts/verify.sh`: het script op losse bestanden en op een commit, en
het stuk shell uit beide workflows, letterlijk uit de YAML gehaald en gedraaid
met een nep-`git push`: een geweigerde commit geeft geen push en wel een
issue. Dat de workflows op GitHub zo lopen, laat pas een echte run zien.

Daarna dichtgezet, elk met een case die de oude versie doorliet:

- Tags worden ook op sleutels gelezen, en alleen `!!map`, `!!seq`, `!!str`,
  `!!int`, `!!float`, `!!bool`, `!!null` en `!!merge` mogen. Een
  `!!binary`-sleutel is voor go-yaml (Argo) de gedecodeerde tekst, dus
  `!!binary bWV0YWRhdGE=` was voor Argo `metadata` en voor yq niet. Ook
  `!!omap`, `!!set` en `!!timestamp` zijn nu geweigerd; geen tenantbestand
  gebruikt er een.
- Geen submappen onder `values/tenants/`. De git-generator leest
  `tenant-*.yaml` met legacy globbing, waarin `*` over `/` heen loopt, zodat
  `tenants/tenant-x/values.yaml` ook een tenantbestand is; het script keek
  alleen naar de bestandsnaam. Weigeren is eenvoudiger dan Argo's glob
  nabouwen en geldt voor beide manieren van globben. `validate-values.sh`
  weigert ze nu ook in de werkboom (`check-tenant-params.sh --dir`).
- Alleen gewone bestanden (mode 100644 of 100755). Van een symlink gaf
  `git show` het pad waar hij naar wijst, terwijl Argo de inhoud leest. Ook
  `validate-values.sh` weigert een symlink als tenantbestand.
- Beide promotiejobs installeren dezelfde gepinde yq (v4.44.3) als
  `governance-check.yaml`, zodat de check bij de promotie en op de PR
  hetzelfde leest.
- Het issue van `scheduled-merge.yaml` noemt de PR en zegt dat die op main en
  canary blijft. Waar een handmatige `git push origin main:release` staat
  beschreven (`CLAUDE.md`, `docs/ARCHITECTURE.md`, de workflow), staat nu
  eerst `bash nextcloud-platform/scripts/check-tenant-params.sh --commit main`.
