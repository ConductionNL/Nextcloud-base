### Gewijzigd — 2026-12-02 (live-prod naar NC 35)

`image.tag` van `34.0.6-fpm` naar `35.0.3-fpm` (Nextcloud Hub 26 Summer).
Enkele stap, geen overgeslagen major: `34.0.6-fpm` was al de laatste
34.x-patch, een vereiste voordat de volgende major mag. `35.0.3-fpm` is de
laatste 35.x-patch.

Vooraf gecontroleerd: Postgres op live-prod draait 16.6, ruim binnen de
door NC 35 vereiste 14–18. Geen database-upgrade nodig.

**Let op bij het volgen van deze rollout**: bij de vorige core-bump
(33→34, zie #204) liep de officiële Nextcloud-upgrade zelf foutloos door
en zette zelf maintenance mode weer uit, maar bleef de instantie daarna
alsnog in maintenance mode staan — veroorzaakt door Conduction's eigen
`before-starting`-hook (de Conduction Apps Bootstrap), die zijn eigen
maintenance-aan/uit niet logt en hem kennelijk niet standaard weer uitzet.
Geen fout in de logs, geen OOM, gewoon een losse eind. Toen met de hand
verholpen via `occ maintenance:mode --off`. Reken op hetzelfde na deze
sync, en controleer `status.php`'s `maintenance`-veld in plaats van alleen
pod-health.
