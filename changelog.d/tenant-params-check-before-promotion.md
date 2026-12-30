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

Nieuwe suite `nextcloud-platform/tests/run-tenant-params-tests.sh` (10 cases),
ook in `scripts/verify.sh`: het script op losse bestanden en op een commit, en
het stuk shell uit beide workflows, letterlijk uit de YAML gehaald en gedraaid
met een nep-`git push`: een geweigerde commit geeft geen push en wel een
issue. Dat de workflows op GitHub zo lopen, laat pas een echte run zien.
