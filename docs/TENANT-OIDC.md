---
last_reviewed: 2026-12-30
owner: info@conduction.nl
---

# Een OIDC-loginprovider per tenant (`tenant.oidc`)

Een tenant kan in zijn tenant-bestand één single sign-on provider declareren.
Daarmee krijgt een tenant zonder shell (zoals `zuiddrecht-prod`) een knop
"Inloggen met uw gemeenteaccount" die via Keycloak inlogt, zonder dat iemand
`occ` in de pod draait.

> **Stand van zaken.** Deze pagina beschrijft het blok, de validatie en hoe de
> install-hook het blok gaat gebruiken. De validatie staat in
> `validate-values.sh`. De hookstap die `user_oidc` installeert en de provider
> aanmaakt is nog niet gebouwd: dat is Nextcloud-base#243, een wijziging aan de
> hooktekst in `values/common.yaml` die een mens bouwt. Tot die er is, leest
> niets dit blok: een tenant met het blok draait exact zoals zonder.

## Het blok

```yaml
tenant:
  name: zuiddrecht-prod
  # ...
  oidc:
    identifier: keycloak                 # naam van de provider in user_oidc
    discoveryUrl: https://iam.example.org/realms/zuiddrecht/.well-known/openid-configuration
    clientId: nextcloud
    clientSecretRef:                     # Kubernetes Secret in de namespace van de tenant
      name: nextcloud-oidc
      key: client-secret
    buttonLabel: Inloggen met uw gemeenteaccount
    uidClaim: preferred_username         # optioneel
```

| Sleutel | Verplicht | Betekenis |
|---|---|---|
| `identifier` | ja | De naam waaronder `user_oidc` de provider kent. Kleine letters, cijfers en koppeltekens, maximaal 63 tekens. Wijzig hem niet na de eerste start: een andere naam is een andere provider. |
| `discoveryUrl` | ja | De OpenID-discovery-URL van de realm. Alleen `https://`. |
| `clientId` | ja | De client id zoals die in Keycloak staat. |
| `clientSecretRef.name` / `.key` | ja | Het Kubernetes Secret, in de namespace van de tenant, met het client secret, en de sleutel daarin. |
| `buttonLabel` | nee | De tekst op de loginknop. Zonder label toont `user_oidc` de identifier. |
| `uidClaim` | nee | De claim die de Nextcloud-gebruikersnaam wordt. Zie "Bestaande gebruikers". |

Een tenant zonder `oidc:` verandert niet: het blok is optioneel en niets in de
charts leest het, dus de gerenderde values van zo'n tenant zijn byte voor byte
gelijk aan die van vóór deze wijziging.

## Wat de validator weigert

`./nextcloud-platform/scripts/validate-values.sh` (en dus `scripts/verify.sh` en
CI) weigert een tenant-bestand met:

- een `oidc:`-blok zonder `identifier`, of met een identifier in een andere vorm;
- een `discoveryUrl` die geen `https://`-URL is;
- een ontbrekende `clientId` of `clientSecretRef`;
- een inline secret: `clientSecret`, `client_secret` of `secret` onder `oidc:`,
  of een `clientSecretRef` die een tekst is in plaats van een blok;
- een sleutel die niet in de tabel hierboven staat (een typfout als `uidclaim`
  wordt anders stil genegeerd).

De fixtures staan in `nextcloud-platform/tests/cases/tenant-oidc-*.yaml`.

## Hoe de hook het blok gaat gebruiken (Nextcloud-base#243)

Bij elke start, in de bestaande `before-starting`-hook:

1. Staat er geen `oidc:`-blok, dan doet de stap niets.
2. Anders: `occ app:install user_oidc` (of `app:enable` als hij er al is).
3. Het client secret komt als omgevingsvariabele in de pod uit
   `clientSecretRef`, via `secretKeyRef`. Het staat nooit in values, git of de
   hooktekst.
4. `occ user_oidc:provider <identifier> --clientid=... --clientsecret="$SECRET"
   --discoveryuri=... --unique-uid=0 --mapping-uid=<uidClaim>`. Dat commando maakt
   de provider aan of werkt hem bij, dus een tweede start verandert niets.
5. Is het blok weggehaald, dan verwijdert de stap de provider die de hook eerder
   aanmaakte (`occ user_oidc:provider:delete <identifier>`). De hook onthoudt de
   identifier in zijn state-bestand, zodat hij alleen zijn eigen provider weghaalt.

## Bestaande gebruikers

Met `uidClaim: preferred_username` en `--unique-uid=0` wordt de Keycloak-
gebruikersnaam letterlijk de Nextcloud-gebruikersnaam. `user_oidc` koppelt een
inlog aan een bestaand account met dezelfde naam als "soft auto provisioning" aan
staat (de systeeminstelling `user_oidc` → `soft_auto_provision`, standaard aan).
Dan komt een Keycloak-gebruiker `jansen` in het bestaande account `jansen`, niet
in een nieuw account. Staat het uit, dan weigert `user_oidc` de inlog voor een
naam die al bestaat. #243 controleert dit gedrag op de geïnstalleerde versie en
werkt deze alinea bij met wat het meet.

## Waarom zo

- **Eén provider, geen lijst.** De vraag is één knop per gemeente, naar één
  Keycloak-realm. Een lijst maakt de hook en de validatie ingewikkelder voor een
  geval dat niemand vraagt. Komt dat geval, dan wordt `oidc` een lijst met een
  migratie; tot dan is één blok eenvoudiger te lezen en te toetsen.
- **Een verwijzing naar een Secret, nooit het secret zelf.** Tenant-bestanden
  staan in een publieke repo. Een sleutel `clientSecret` alleen al nodigt uit om er
  een waarde in te zetten; daarom weigert de validator de sleutel, ook leeg. Het
  Secret maakt een mens aan, zoals elk ander tenant-secret (`docs/SECRETS.md`).
- **Alleen https.** Over http kan iemand onderweg de discovery-respons
  vervangen en daarmee de sleutels waarmee Nextcloud tokens controleert.
- **De vorm in de validator, de werking in de hook.** De validator kan een
  fout in het bestand vinden vóór de merge, zonder cluster. Of Keycloak de client
  kent, kan alleen de hook bij de start zien; dat hoort daar.
- **De hook apart, door een mens.** Een wijziging aan de hooktekst verandert de
  `hooks-hash` en herstart elke tenant-pod. Volgens `docs/agents.md` is dat
  mensenwerk; daarom is het verhaal gesplitst en komt eerst alleen het contract
  (dit blok en zijn validatie).
