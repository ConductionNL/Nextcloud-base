### Toegevoegd — 2026-12-30 (OIDC-loginprovider in de tenant-values)

Een tenant kan in zijn tenant-bestand één single sign-on provider declareren
onder `tenant.oidc` (identifier, discovery-URL, client id, een verwijzing naar het
Secret met het client secret, knoptekst en uid-claim). `validate-values.sh`
weigert een blok zonder identifier, met een discovery-URL die niet over https
loopt, met een inline secret of met een onbekende sleutel; de fixtures staan in
`nextcloud-platform/tests/cases/tenant-oidc-*.yaml`. Uitleg en de redenen in
`docs/TENANT-OIDC.md`.

Nog niets leest het blok: de install-hookstap die `user_oidc` installeert en de
provider aanmaakt volgt in Nextcloud-base#243. Tenants zonder het blok renderen
ongewijzigd. Raakt geen draaiende tenant.
