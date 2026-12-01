### Gewijzigd — 2026-12-01 (oudeijsselstreek-accept: OpenCatalogi 1.0.11)

`tenant-oudeijsselstreek-accept` pint `opencatalogi` op `1.0.11`. Tot nu toe had
de tenant geen pin. De bootstrap installeert een ongepinde app één keer uit de app
store en werkt hem daarna niet meer bij. Daardoor draait de tenant nog een versie
van vóór de SSRF-fix in `POST /api/directory` (opencatalogi#729, opgelost in #737).
1.0.11 is de eerste stabiele release met die fix. De app store biedt op dit moment
geen stabiele OpenCatalogi-release aan, dus een update via de normale weg kan niet.

Dit is eerst een test op accept. Controleer na de sync:

- `POST /apps/opencatalogi/api/directory` met `directory=http://127.0.0.1/` geeft
  400 "resolves to a disallowed (internal) address";
- de publicatielijst van de woo-website, met sortering en jaarfilter;
- de categoriefilters: de site roept `/search/publications` aan, en in 1.0.11 komt
  dat pad bij een nieuwe route (`search#show`) uit in plaats van bij
  `publications#show`;
- de detailpagina en de bijlagen van een publicatie;
- het Nextcloud-log op fouten uit de nieuwe repair steps.

Slaagt dat, dan volgen `oudeijsselstreek-prod` en de andere tenants op 1.0.9.
OpenRegister blijft ongepind en dus ongewijzigd.
