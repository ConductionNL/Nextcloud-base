### Gewijzigd: 2026-12-29 (gereserveerde tenantsleutels: de check faalt dicht)

`validate_tenant_reserved_top_level_keys` in `validate-values.sh` las de
sleutels met yq, met de foutuitvoer weggegooid en via een procesvervanging.
Faalde yq, dan las de lus niets en kwam het bestand erdoor. yamllint, de
syntaxcheck ervoor, evalueert geen merge keys, dus een bestand met
`<<: *a` waarin `a` een scalar is, haalde zo stil deze check. Nu vangt de
functie de uitvoer van yq in een variabele en weigert hij het bestand als yq
faalt, met de melding "kan de sleutels niet lezen". Nieuwe validator-case
`tenant-gereserveerde-sleutel-onleesbaar`; zonder de fix faalt hij.

Daarnaast las de check de sleutels alleen na `explode(.)`, en yq laat daarbij
een merge key met een inline map (`<<: {metadata: ...}`) vallen, terwijl een
YAML-parser als die van Argo hem wel samenvoegt. Zo kwam een top-level
`metadata` er via een inline merge key toch door. De check leest de sleutels
nu ook zonder `explode(.)` en weigert een merge key op het hoogste niveau.
Geen tenantbestand gebruikt er een. Nieuwe validator-case
`tenant-gereserveerde-sleutel-merge-inline`; zonder de fix faalt hij.

De check koos de niveaus op tag (`!!map`, `!!seq`). Een eigen tag op de
root-map (`--- !x`) veranderde de tag, dus las de check geen enkele sleutel
en kwam `metadata` erdoor, terwijl Argo (go-yaml) de map op soort leest en de
tag negeert. Nu kiest de check op soort (`kind`) en weigert hij elke tag
buiten de kern-tags van YAML, in het hele bestand; geen tenantbestand gebruikt
er een. De melding bij een yq-fout noemt niet meer `explode(.)`, want ook de
gewone leesactie kan falen. Nieuwe validator-case
`tenant-gereserveerde-sleutel-tag`; met de oude selectie faalt hij.
