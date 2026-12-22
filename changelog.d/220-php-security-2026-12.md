### Gewijzigd — 2026-12-18 (Nextcloud-images op PHP 8.3.38 / 8.5.14, security)

PHP heeft op 2026-12-17 securityreleases uitgebracht (8.3.38, 8.5.14). Van de
fixes is in onze opzet alleen het achterblijven van tijdelijke bestanden bij
afgebroken uploads werkelijk misbruikbaar (schijf vol, zonder inlog), versterkt
door `post_max_size` 16G. Een pod-herstart ruimt `/tmp` op; deze update haalt de
oorzaak weg.

- Platform-default in `values/common.yaml`: `nextcloud:32.0.15-fpm` blijft
  dezelfde tag, met de digest van de herbouw op PHP 8.3.38 (image-config:
  `PHP_VERSION=8.3.38`, `NEXTCLOUD_VERSION=32.0.15`). Raakt alle tenants zonder
  eigen `image:`-override.
- In tenant-PR #219 (mag buiten het platformvenster):
  - de zeven soap-tenants (`ermelo-prod`, `harderwijk-prod`,
    `meerinzicht-prod`, `rijswijk-accept`, `rijswijk-prod`, `vaals-accept`,
    `zeewolde-prod`) naar de herbouwde `32.0.15-fpm-soap` (PHP 8.3.38);
  - `bct-accept` van `35.0.3-fpm-soap` naar `35.0.4-fpm-soap`, en `live-prod`
    (`35.0.3-fpm`) en `opencatalogi-prod` (`35.0.2-fpm`) naar
    `35.0.4-fpm`, nu per digest gepind. Docker Hub heeft 35.0.3 en 35.0.2
    niet herbouwd; 35.0.4 is de enige 35-tag op PHP 8.5.14. Dat is een
    Nextcloud-patchupgrade binnen 35.0.x.

Let op na de sync van de 35-tenants: controleer het `maintenance`-veld in
`status.php` (zie de rollout van live-prod naar NC 35).

Uitgerold op vrijdag 2026-12-18 overdag, buiten het platformvenster, via een
handmatige `scheduled-merge`-run met `ignore_window` (canary-poort blijft
actief). Besluit van 2026-12-17: deze update niet over het weekend laten liggen.
