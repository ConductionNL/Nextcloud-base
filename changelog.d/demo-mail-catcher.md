### Toegevoegd — 2026-12-14 (mail catcher voor demo-tenants)

Demo-tenants versturen geen echte mail meer: met `tenant.mail.catcher: true`
gaat alles naar één gedeelde Mailpit. Bouwt voort op `tenant.mail` (#146).

- Nieuwe chart `charts/demo-mail-catcher` (Mailpit v1.34.1, niet als root,
  read-only rootfs, NetworkPolicy: SMTP alleen uit tenant-namespaces) en
  Application `argo/apps/platform-demo-mail.yaml` in namespace
  `platform-demo`, web-UI op `mail.demo.commonground.nu` achter een door ESO
  gegenereerd wachtwoord.
- `nextcloud-tenants`: bij `catcher: true` SMTP naar
  `mailpit.platform-demo.svc.cluster.local:1025`, zonder TLS en login.
  Alle bestaande tenants renderen byte-gelijk.
- Validator: `catcher` als boolean, niet samen met `port` of `secure`. Drie
  fixtures; nieuwe suite `run-mail-catcher-tests.sh` in `scripts/verify.sh`.

Platformwijziging (nieuwe Application in `argo/`): mergen ma tot do na 17:00,
daarna `nextcloud-platform-bootstrap` handmatig syncen. Niet op een cluster
gedraaid.
