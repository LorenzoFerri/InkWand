# VectoSlate

Ich benutze mein iPad mit dem Apple Pencil als Grafiktablet am Rechner – und inzwischen auch als kleinen Bildschirm, der das Rechnerbild live aufs iPad spiegelt. Die App auf dem iPad heißt **VectoSlate**. Drinnen heißt nach wie vor alles InkWand, das war mir zu viel Umbenennen.

Das hier ist mein Fork von [LorenzoFerri/InkWand](https://github.com/LorenzoFerri/InkWand). Die Grundidee ist seine, der Rest ist nach und nach dazugekommen, weil ich es im Alltag gebraucht habe: der Grafikscreen-Modus, die Krita-Anbindung für die Knöpfe am iPad, die Sprachen in den Optionen, die Windows-Version und ein paar Stellen, an denen es bei mir auf Linux gehakt hat.

## Was es kann

- **Zeichnen mit Druck und Neigung.** Der Stift überträgt, wie fest du drückst und wie er gekippt ist. Radierer-Knopf inklusive.
- **Zwei Modi.** Im *Grafiktablet*-Modus ist das iPad eine leere Zeichenfläche, und du siehst deinen Strich direkt auf dem iPad. Im *Grafikscreen*-Modus siehst du stattdessen das Live-Bild vom Rechner – und der Stift malt genau auf diesem Bild. Umgeschaltet wird in den Optionen am iPad, die Auswahl merkt sich die App.
- **Knöpfe am iPad-Rand.** Rückgängig, Wiederholen, Pinsel kleiner/größer, Deckkraft runter/rauf und Ziehen mit gedrückter Leertaste. In Krita kommen die als echte Krita-Aktionen an (dazu unten mehr), sonst tippt der Server einfach die passenden Tasten.
- **Kopplung mit Code oder per Tippen.** Beim ersten Verbinden gibst du einen 6-stelligen Code ein oder bestätigst die Anfrage am Rechner. Danach merkt sich der Server dein iPad, und die Verbindung ist verschlüsselt. Der Server nimmt nichts an, bevor die Anmeldung durch ist.
- **WLAN oder USB.** Beides geht. Im *Auto*-Modus wartet die App kurz (drei Sekunden) und nimmt USB, wenn ein Kabel steckt – ohne Kabel geht es nach der Wartezeit per WLAN weiter.
- **Sprachen in den Optionen.** Die App-Oberfläche gibt es auf Deutsch und Englisch, umschalten kannst du direkt am iPad. Die Übersetzungen tippe ich nicht von Hand ab, die werden automatisch erzeugt.
- **Start beim Anmelden.** Wer will, lässt den Server gleich mit dem Rechner starten. Geht auf allen drei Systemen.

Was es nicht kann, sage ich gleich dazu: Auf Windows verhält sich der Stift wie eine Maus – ohne Druck und ohne Neigung. Am Mac ist es ein richtiger Stift, auf Linux auch. Mehr dazu bei den Anforderungen.

## Die Modi im Detail

**Grafiktablet** ist der ursprüngliche Modus: leere Fläche, du siehst nur deinen Strich.

**Grafikscreen** spiegelt den Rechner aufs iPad. Das Bild wird in das Zeichenfeld gestreckt (16:9), so wie es das Tablet-Feld vorgibt – nur so bleibt der Stift immer genau unter der Spitze, egal welches Seitenverhältnis dein Monitor hat. Ein zweiter Strich direkt auf dem iPad wird in diesem Modus nicht gezeichnet, sonst würde er doppelt und versetzt aussehen.

Die Bildübertragung ist für beide Wege getrennt eingestellt, weil USB und WLAN sich ganz anders verhalten:

| Weg | Bildgröße | Bilder pro Sekunde | Qualität |
| --- | --- | --- | --- |
| USB | bis 1600×1200 | 45 | 0,50 |
| WLAN | bis 1600×1200 | 30 | 0,60 |

Klingt erst mal falsch herum – USB ist doch schneller, oder? Ist es auch nicht so einfach: Über USB läuft alles durch den iproxy-Tunnel, und der schafft in der Praxis nur um die 5 MB pro Sekunde. Mit großen Bildern wurde das Bild dadurch *ruckeliger* als per WLAN. Deshalb startet USB mit kleineren Bildern, und der Server passt die Qualität laufend herunter, wenn die Leitung nicht hinterherkommt. Im Log steht die Zeile `display frame stats` mit `sent=` und `delivered=` – wenn `delivered` hinterherhinkt, ist die Leitung der Engpass.

## Was du brauchst

### Linux (Rechner-Seite)

- Linux mit `/dev/uinput` und dem Recht, es zu öffnen (das `uinput`-Modul muss geladen sein).
- Swift 6 zum Bauen.
- Für den USB-Modus: `iproxy` (aus libimobiledevice/usbmuxd).
- Fürs Auffinden im WLAN: `avahi-publish-service`.

Auf Arch ungefähr so:

```bash
sudo pacman -S swift gtk3 libimobiledevice usbmuxd avahi
sudo modprobe uinput
```

Rechte für `/dev/uinput` am saubersten über Gruppe (`input`) oder eine udev-Regel vergeben, dann ab- und wieder anmelden.

### macOS (Rechner-Seite)

Läuft, inklusive Druck, Neigung und Radierer. macOS fragt beim ersten Start nach Berechtigungen (Bedienungshilfen, Eingabeüberwachung und für den Grafikscreen die Bildschirmaufnahme) – die einfach erlauben, sonst bleibt der Stift stumm. Fürs Bild nimmt der Server das Hauptdisplay.

### Windows (Rechner-Seite)

Läuft, aber mit Einschränkung: Der Stift wird als Maus geschickt. Druck, Neigung und die Radierer-Spitze kommen bei Windows-Programmen nicht an. Die Knöpfe Stift/Radierer funktionieren trotzdem, wenn das Krita-Plugin läuft, weil die Eraser-Mode dann direkt in Krita umgeschaltet wird.

Außerdem: Windows meldet sich nicht per Bonjour, die Suche läuft über UDP – die Firewall muss Port 24817 durchlassen. Für USB liegt `iproxy.exe` auf der PATH. Der Server startet standardmäßig ohne Fenster; mit `--ui` gibt es ein Einstellungsfenster, dafür muss die Windows App Runtime 1.5 installiert sein.

### iPad

- Ein iPad mit Apple Pencil.
- Die App baust du mit Xcode selbst (Projekt in `Apps/iPad/`, Ziel ist iPadOS 17 oder neuer) und installierst sie mit deiner eigenen Entwickler-Signatur. Einen App-Store-Build gibt es hier nicht.

## Bauen

Server (Linux/macOS):

```bash
swift build --package-path Apps/Server -c release --product InkWandServer
Apps/Server/.build/release/InkWandServer
```

Server (Windows, in PowerShell):

```powershell
swift build --package-path Apps\Server -c release --product InkWandServer
```

Gemeinsame Tests laufen mit `swift test --package-path Packages/InkWandCore`.

Im Projektroot liegen drei Release-Ordner: `Release-linux-x86_64` (da liegt das fertige Linux-Binary drin), `Release-macos-arm64` und `Release-windows-x86_64`. Ehrlich gesagt: Die macOS- und Windows-Binaries musst du auf dem jeweiligen System bauen – von Linux aus lassen sich keine bauen, dafür fehlen hier die SDKs. In den Ordnern steht genau, wie es geht.

## Verbinden

1. Server am Rechner starten. Er lauscht auf Port 24817 (WLAN) und macht den USB-Tunnel selbst auf.
2. VectoSlate am iPad öffnen, Server aussuchen.
3. Koppeln: Code eingeben oder Anfrage am Rechner bestätigen. Danach kennt der Server dein iPad.

Gespeicherte Geräte liegen in `trusted-peers.json` (Linux: `~/.local/share/inkwand/`, macOS: `~/Library/Application Support/InkWand/`, Windows: `%LOCALAPPDATA%\InkWand\`).

## Mit Krita

Die Knöpfe am iPad sind am schönsten mit dem Krita-Plugin: Der Server sagt Krita über eine lokale Verbindung (Port 24819) direkt, welche Aktion gemeint ist. Dann ist es egal, welches Tastaturlayout du hast und wie deine Krita-Tastenkürzel eingestellt sind.

Installieren:

```bash
Apps/KritaPlugin/install.sh
```

Danach Krita neu starten, in den Einstellungen unter *Python Plugin Manager* **InkWand** einschalten und noch einmal neu starten. Auf Windows kopierst du `Apps/KritaPlugin/inkwand/` von Hand nach `%APPDATA%\krita\pykrita` und machst dieselben zwei Neustarts.

| iPad-Knopf | was in Krita passiert |
| --- | --- |
| Undo / Redo | `edit_undo` / `edit_redo` |
| Pinsel kleiner / größer | `decrease_brush_size` / `increase_brush_size` |
| Deckkraft runter / rauf | `decrease_opacity` / `increase_opacity` |
| PEN / ERASE | Radierer aus / an |

Ohne Plugin tippt der Server stattdessen die Tastenkürzel (Ctrl+Z und so weiter) und passt sich dabei ans Tastaturlayout an – auf einer deutschen Tastatur ist das Z eben woanders. Falsch geraten? Mit `INKWAND_KEYBOARD_LAYOUT=de` kannst du es zwingen. Deine belegten Tasten stehen in `pad-bindings.json` und überleben einen Layoutwechsel.

Im Log siehst du, was passiert ist: `via krita-plugin` ist gut, `via virtual-keys` heißt, das Plugin war nicht erreichbar.

## Grafikscreen

So holst du das Rechnerbild aufs iPad: Am iPad in den Optionen **Modus → Grafikscreen** wählen. Zurück geht es mit **Grafiktablet**.

Was der Rechner dafür braucht, je nach System:

- **Linux:** Hyprland/Wayland mit `grim` (spiegelt den Monitor, auf dem Krita läuft). Ohne `grim` geht es auch per X11 mit `ffmpeg`.
- **macOS:** das eingebaute `screencapture`, braucht die Bildschirmaufnahme-Erlaubnis. Gespiegelt wird das Hauptdisplay.
- **Windows:** `ffmpeg` (gdigrab), sonst ein Screenshot per PowerShell als Notlösung. Gespiegelt wird der Hauptmonitor.
- Dazu das Krita-Plugin (fürs Zeichnen) und eine normale, gekoppelte Verbindung.

Ob alles da ist, prüft auf Linux:

```bash
Apps/Server/scripts/display-check.sh
```

Das Skript macht eine Testaufnahme und sagt dir, wie groß sie ist und wie lange sie gedauert hat.

## Wenn etwas klemmt

- **Kein Druck, Stift wie eine Maus:** Auf Linux fast immer die `/dev/uinput`-Rechte oder das Modul ist nicht geladen. Auf Windows ist es normal (siehe oben), auf macOS fehlen dann meist die Berechtigungen.
- **Knöpfe tun in Krita nichts:** Plugin installiert *und* eingeschaltet? Zweimal neu gestartet? Steht in `~/.local/state/inkwand/krita-bridge.log` die Zeile `listening on 127.0.0.1:24819`, läuft es.
- **Grafikschema bleibt schwarz:** Meistens findet der Server die Aufnahme-Region nicht. `display-check.sh` laufen lassen und prüfen, ob `grim` (bzw. `ffmpeg`) eine Testaufnahme schafft.
- **Bild ruckelt:** Die `display frame stats`-Zeile im Server-Log ansehen. `delivered=` muss ungefähr bei `sent=` liegen. Wenn nicht: Bild kleiner oder Qualität runter. Über USB ist oft der Tunnel zu langsam – kleineres Bild hilft mehr als alles andere.
- **iPad findet den Server nicht:** Gleiches WLAN? Lokaler Netzwerkzugriff am iPad erlaubt? Port 24817 in der Firewall offen (auf Windows auch UDP)?
- **USB geht nicht:** `iproxy` installieren bzw. schauen, ob usbmuxd läuft. Der Server startet den Tunnel selbst mit, eine eigene laufende iproxy-Instanz geht auch.
- **Fenster vom Server erscheint nicht (Linux):** GTK3 muss installiert sein. Auf Windows läuft der Server ohne `--ui` bewusst kopflos.
- **Modus merkt sich die App nicht:** Am iPad einfach neu wählen – die Auswahl wird lokal gespeichert.
- **Autostart zeigt auf eine alte Datei:** Im Server kurz aus- und wieder einschalten, dann schreibt er den neuen Pfad.

## Aufbau

```text
Apps/iPad/          die VectoSlate-App (SwiftUI)
Apps/Server/        der Server am Rechner (Linux / macOS / Windows)
Apps/KritaPlugin/   das Krita-Plugin für die Knöpfe
Packages/InkWandCore/  gemeinsamer Code: Protokoll, Kopplung, Verschlüsselung
```

## Credits und Lizenz

Die ursprüngliche Idee und das Projekt kommen von [Lorenzo Ferri / InkWand](https://github.com/LorenzoFerri/InkWand). Meine Änderungen stehen hier im Fork.

Eine Lizenzdatei gibt es weder hier noch im Original. Die Rechte bleiben beim ursprünglichen Autor – wer den Code weiterverwenden will, braucht seine Erlaubnis.
