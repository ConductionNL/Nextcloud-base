### Gewijzigd: 2026-12-29 (gereserveerde tenantsleutels: de check faalt dicht)

`validate_tenant_reserved_top_level_keys` in `validate-values.sh` las de
sleutels met yq, met de foutuitvoer weggegooid en via een procesvervanging.
Faalde yq, dan las de lus niets en kwam het bestand erdoor. yamllint, de
syntaxcheck ervoor, evalueert geen merge keys, dus een bestand met
`<<: *a` waarin `a` een scalar is, haalde zo stil deze check. Nu vangt de
functie de uitvoer van yq in een variabele en weigert hij het bestand als yq
faalt, met de melding "kan de sleutels niet lezen". Nieuwe validator-case
`tenant-gereserveerde-sleutel-onleesbaar`; zonder de fix faalt hij.
