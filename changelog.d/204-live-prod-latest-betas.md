### Gewijzigd — 2026-12-02 (live-prod op NC 34 en de laatste beta van opencatalogi en integriq)

`opencatalogi` van `2.1.56-beta.20261118105009` naar `2.1.61-beta.20261201112535`,
`integriq` van `0.4.19-beta.20261118105601` naar `0.4.22-beta.20261202093331`.
`openregister` blijft ongemoeid op `2.1.47-beta.1`.

NC-kernimage van `33.0.11-fpm` naar `34.0.6-fpm`. Binnen het door alle drie
gepinde apps opgegeven `max-version="35"`, dus ondersteund.

Expliciet nagekeken voor deze wijziging: de bug die de NC 32→33-upgrade op
2026-11-19 een 4 dagen durende onherstelbare crash-loop in joeg (#193–#199) —
`SeedFlowRunTriggerSubject::everyRun()` laadde de volledige `flow_runs`-tabel
(6.565 rijen / 416MB) in het geheugen vóór verwerking, wat op elke
core-upgrade opnieuw afspeelt via `installAppLastSteps()` — is inmiddels
gefixt in de gepinde `openregister 2.1.47-beta.1`: de repair-stap itereert nu
pagina voor pagina via een generator in plaats van alles te verzamelen.

Core-upgrades zijn eenrichtingsverkeer: NC weigert data terug te draaien
zodra de migratie heeft gedraaid, zoals #199 liet zien. Zorg dat de sync in
één keer doorloopt en volg de pod na het syncen.
