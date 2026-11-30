# Screen Commander

Menüleisten-App (macOS 14+, Apple Silicon und Intel) zum Trennen und Verbinden externer Displays in macOS
und zur DDC/CI-Steuerung (Eingang, Helligkeit, Lautstärke). Hauptzweck: Ein Monitor (ZOWIE XL2750),
an dem auch ein PC hängt, wird beim Umschalten auf den PC in macOS getrennt, damit keine Fenster
und keine Maus auf einem unsichtbaren Display landen. Beim Zurückschalten wird er wieder verbunden
und das Arrangement wiederhergestellt.

Funktionen:
- Displays trennen/verbinden (SkyLight, privat), Arrangement wird gespeichert und wiederhergestellt
- DDC: Eingang (VCP 0x60), Helligkeit (0x10), Lautstärke (0x62); Auflösung/Modus wählen
- Profil „Zum PC“ / „Zum Mac“: Eingang umschalten und Display trennen bzw. verbinden
- Automatik (optional): erkennt Eingangswechsel und Ausschalten am Monitor (Polling 0xD6 + 0x60) und
  trennt/verbindet selbst
- Fensterpositionen: Fenster des getrennten Displays werden gesichert und nach dem Verbinden zurückverschoben
- Globale Kurzbefehle, Protokoll, Start beim Login

## Build

Voraussetzungen: Xcode 16+, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
xcodebuild -project ScreenCommander.xcodeproj -scheme ScreenCommander -configuration Debug -derivedDataPath build build
xcodebuild -project ScreenCommander.xcodeproj -scheme sccli -configuration Debug -derivedDataPath build build
xcodebuild -project ScreenCommander.xcodeproj -scheme ScreenCommanderTests -configuration Debug -derivedDataPath build test
open "build/Build/Products/Debug/Screen Commander.app"
```

### Release-Build für Intel / Apple Silicon

```sh
scripts/build-app.sh intel      # x86_64           -> dist/intel/
scripts/build-app.sh arm        # arm64            -> dist/arm/
scripts/build-app.sh universal  # arm64 + x86_64   -> dist/universal/
```

Im Ausgabeordner liegen `Screen Commander.app`, `sccli` und ein ZIP der App.

DDC läuft je nach Hardware über zwei Wege (`DDCBackend`), ausgewählt pro Display beim Registry-Scan:

| Mac | Schnittstelle | Registry-Eintrag |
|---|---|---|
| Apple Silicon | privates `IOAVService` (dlsym) | `DCPAVServiceProxy` |
| Intel | öffentliches IOKit-I2C (`IOFBCopyI2CInterfaceForBus`, `IOI2CSendRequest`) | `IOFramebuffer` |

`SystemDDCTransport` leitet jeden Zugriff an das passende Backend weiter; `sccli ddc list` zeigt es an.

Ohne weitere Einrichtung wird ad-hoc signiert (`CODE_SIGN_IDENTITY = -`). Für die Fensterwiederherstellung
siehe [Signatur und Bedienungshilfen](#signatur-und-bedienungshilfen).

Kein Sandbox (private Frameworks, IOAVService). Einstellungen liegen in der Domain
`de.coding9.screencommander` (Schlüssel `appSettings.v1`, JSON).

## sccli

Kommandozeilen-Werkzeug mit demselben Core: `build/Build/Products/Debug/sccli`.
Displays werden per ID, UUID oder Namensteil angegeben (z. B. `5`, `ZOWIE`, `DELL`).

| Kommando | Zweck |
|---|---|
| `list` | Displays inkl. von Screen Commander getrennter |
| `disable <display>` | in macOS trennen (Sicherheitsregeln, Arrangement wird gespeichert) |
| `enable <display> [--no-input]` | verbinden, Eingang auf Mac-Eingang setzen, Arrangement wiederherstellen |
| `reconnect-all [--no-input]` | alle gespeicherten getrennten Displays verbinden |
| `modes <display>` / `set-mode <display> <mode-id>` | Modi anzeigen / setzen |
| `toggle-test <display> [--seconds N] [--ddc-probe]` | trennen, prüfen, wieder verbinden (ohne Eingangswechsel) |
| `ddc list` | DDC-Zuordnung (IORegistry-Proxy ↔ Display) |
| `ddc get <display> <vcp>` / `ddc set <display> <vcp> <wert>` | VCP lesen / schreiben, z. B. `ddc get ZOWIE 0x60` |
| `watch <display> [intervall]` | 0x60 pollen und Änderungen ausgeben |

## Fensterwiederherstellung

Beim Trennen schiebt macOS alle Fenster des Displays auf die verbleibenden Displays und holt sie
nach dem Verbinden nicht zuverlässig zurück. Die App übernimmt das:

- Vor jedem Trennen (manuell, Profil „Zum PC“, Automatik bei Eingangswechsel oder Ausschalten) werden
  Position und Größe aller Fenster gesichert, die überwiegend auf dem betroffenen Display liegen
  (minimierte und Vollbild-Fenster ausgenommen).
- Nach erfolgreichem Verbinden und Wiederherstellen des Arrangements (manuell, „Zum Mac“, „Alle verbinden“,
  Automatik) werden sie zurückverschoben. Ergebnis im Protokoll, z. B. „Fenster wiederhergestellt: 7 von 8“.
- Zuordnung über die Fenster-ID, sonst über App + Fenstertitel bzw. Reihenfolge. Die Sicherung wird zusätzlich
  beim getrennten Display gespeichert und übersteht einen App-Neustart (dann ohne Fenster-ID).
- Die Menüleiste zeigt bei getrennten Displays „N Fenster gesichert“.
- Abschaltbar unter Einstellungen > Allgemein > „Fensterpositionen wiederherstellen“.

Voraussetzung ist die Bedienungshilfen-Berechtigung (Systemeinstellungen > Datenschutz & Sicherheit >
Bedienungshilfen). Fehlt sie, tut die Funktion nichts; die Menüleiste zeigt einen Hinweis, und unter
Einstellungen > Allgemein lässt sie sich anfordern.

## Signatur und Bedienungshilfen

macOS bindet die Bedienungshilfen-Berechtigung an die Code-Signatur. Eine ad-hoc-Signatur ändert sich bei
jedem Build, die Berechtigung geht dann nach jedem Rebuild verloren. Abhilfe ist eine eigene, selbstsignierte
Signatur-Identität (einmalig):

1. `scripts/create-signing-identity.sh` im Terminal ausführen. Es erzeugt die Identität
   „Screen Commander Local“ (Schlüssel + Zertifikat mit Verwendungszweck Code-Signierung), importiert sie in
   den Anmelde-Schlüsselbund, markiert sie als vertrauenswürdig für Code-Signierung (Passwort-Abfrage) und
   legt `Configs/Signing.local.xcconfig` an. Optional fragt es das Schlüsselbund-Passwort ab, damit
   `codesign` ohne Rückfrage signieren darf; sonst beim ersten Build „Immer erlauben“ wählen.
2. Prüfen: `security find-identity -v -p codesigning` listet „Screen Commander Local“.
3. Neu bauen (`xcodegen generate` und `xcodebuild …` wie oben).
4. App starten und die Berechtigung erteilen (Einstellungen > Allgemein > „Berechtigung anfordern“ bzw.
   „Systemeinstellungen öffnen“). Einen alten Eintrag „Screen Commander“ aus der ad-hoc-Zeit vorher mit „–“
   entfernen.

Danach bleibt die Berechtigung über Rebuilds erhalten. Gesteuert wird das über `Configs/Signing.xcconfig`
(Standard `SC_CODE_SIGN_IDENTITY = -`), das optional die gitignorierte `Configs/Signing.local.xcconfig`
einbindet:

```
SC_CODE_SIGN_IDENTITY = Screen Commander Local
```

Ohne diese Datei wird weiterhin ad-hoc signiert; der Build funktioniert auch ohne Identität.

## Sicherheitsregeln

- Das letzte aktive Display wird nie getrennt.
- Ein Display wird nur getrennt (und ein fremder Eingang nur gesetzt), wenn mindestens ein anderes
  verbundenes Display den Mac tatsächlich zeigt (DDC-Eingang = Mac-Eingang; unbekannt zählt als sichtbar).
- Getrennte Displays werden mit UUID, letzter ID und Arrangement gespeichert. Beim App-Start und beim
  Beenden werden sie standardmäßig wieder verbunden (abschaltbar unter Einstellungen > Allgemein).
- Bleibt kein verbundenes Display übrig (z. B. DELL abgezogen), verbindet die App alle gespeicherten Displays.
- Die Automatik pausiert während Display-Ruhezustand (und 10 s nach dem Aufwachen), nach manuellen
  Aktionen (10 s) und nach Fehlern (10 s). Manuell getrennte Displays verbindet sie nicht automatisch.

## Notfall

Wenn kein Bild mehr auf dem Mac ankommt:

1. Kurzbefehl **⌃⌥⌘R** („Alle verbinden“) – verbindet alle getrennten Displays und schaltet sie auf den Mac-Eingang.
2. Per SSH/Terminal: `sccli enable 5` (ZOWIE) oder `sccli reconnect-all`.
3. Am ZOWIE per OSD-Menü den Eingang auf DisplayPort stellen. Läuft die Automatik, verbindet sie den
   Monitor beim ersten Lesen des Wechsels selbst.
4. App beenden (verbindet beim Beenden alle Displays) oder neu starten (verbindet beim Start).
5. Letzter Ausweg: Monitorkabel ab- und wieder anstecken oder Mac neu starten. Die Trennung wird
   mit `permanently` konfiguriert; falls sie einen Neustart überdauert, danach `sccli reconnect-all`.

## Automatik

Pro Tick (Standard 1 s) liest der Watcher Power-Modus (VCP 0xD6) und Eingang (0x60) des überwachten Displays.

| Situation | Reaktion |
|---|---|
| verbunden, 3× fremder Eingang | trennen |
| verbunden, 3× Power ≠ 1 (Power-Knopf) | trennen |
| getrennt, Eingang wechselt von fremd auf Mac-Eingang | sofort verbinden (eine Lesung, keine Wartezeit) |
| getrennt nach Ausschalten, wieder an und auf Mac-Eingang | sofort verbinden |
| getrennt, Mac-Eingang ohne vorherigen Wechsel | nach 3 Lesungen und frühestens 8 s nach dem eigenen Trennen verbinden |
| Lesefehler (Checksumme, leere Antwort) | ignoriert, zählen weder für noch gegen eine Aktion |

Jeder Tick wird ins macOS-Log geschrieben:

```sh
log show --last 10m --info --predicate 'subsystem == "de.coding9.screencommander"' --style compact
```

## BenQ ZOWIE XL2750: Eigenheiten

- Eingangswerte (VCP 0x60): DisplayPort = `0x0F` (Mac), DVI = `0x03`, HDMI 1 = `0x11` (PC), HDMI 2 = `0x12`.
- Der Monitor meldet `max = 0x11`, obwohl `0x12` gültig ist. Für 0x60 wird `max` daher nie als Grenze genutzt.
- **Auto-Eingangssuche:** Fehlt das DP-Signal (Display in macOS getrennt oder Mac im Ruhezustand), wechselt
  der Monitor nach ca. 5 s von selbst auf einen anderen Eingang (meist HDMI 1) und bleibt dort, auch wenn
  das Signal zurückkommt. Beim Verbinden setzt die App den Eingang deshalb explizit auf `0x0F` und
  prüft ihn nach (bis zu 3 Wiederholungen).
- DDC antwortet auch bei fremdem Eingang und während das Display in macOS getrennt ist. Lesezugriffe
  dauern ca. 90–200 ms.
- Während eines Eingangswechsels kommen 1–2 Fehler „invalid reply: bad checksum“. Sie werden ignoriert
  und nicht als Eingangswechsel gewertet (Entprellung: 3 gleiche Lesungen).
- **Power-Modus (VCP 0xD6):** `1` = an, `5` = per Power-Knopf aus. `5` meldet er aber auch, wenn er auf
  DisplayPort ohne Signal steht (Display in macOS getrennt). Der Eingang 0x60 zeigt im ausgeschalteten
  Zustand weiter den letzten Eingang. Unterscheidung daher über den Wechsel: Power-Knopf lässt den Eingang
  gleich, Umschalten am Monitor ändert ihn von fremd auf `0x0F`.
- Nach dem Einschalten wählt der Monitor ohne DP-Signal HDMI 1, solange dort ein Signal anliegt.
- **DDC-Proxy wird neu angelegt:** Nach Aus-/Einschalten erzeugt macOS den `DCPAVServiceProxy` mit neuer
  Registry-ID; alte Handles liefern `I2C write failed (0x10000003)` (MACH_SEND_INVALID_DEST). Der DDC-Service
  verwirft dann den Handle, scannt die IORegistry neu (höchstens alle 2 s pro Display) und wiederholt einmal.
- BetterDisplay parallel kann DDC und Display-Konfiguration stören; die App warnt, wenn es läuft.
