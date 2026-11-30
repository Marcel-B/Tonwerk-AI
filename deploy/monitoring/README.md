# Monitoring: Prometheus, Loki, Grafana

Ein kleiner Monitoring-Stack für Tonwerk und weitere Apps. Er läuft **nicht auf dem Mac mini**: Prometheus, Loki und Grafana brauchen zusammen 1 bis 2 GB Arbeitsspeicher, die YuE2, ACE-Step und das Textmodell dort selbst brauchen. Gedacht ist ein LXC-Container oder eine VM auf dem Proxmox mit Docker und Tailscale.

```
Mac mini (Tonwerk)                          Proxmox (dieser Ordner)
  GET /metrics  <── tailscale serve :8443 ── Prometheus :9090 ──┐
  Protokoll     ── POST :3100 ─────────────> Loki       :3100 ──┼─> Grafana :3000
                                                                 │
  weitere Apps  <── /metrics, Logs ───────── (je eine Datei in prometheus/targets/)
```

## Einrichten mit dem Skript

`proxmox-lxc.sh` erledigt alles auf dem Proxmox-Host (als root in dessen Shell; der erste Befehl holt diesen Ordner von GitHub nach `/root/monitoring`): Es legt einen Debian-12-LXC an (2 GB RAM, 2 Kerne, 20 GB, unprivilegiert, mit Nesting und TUN für Docker und Tailscale), installiert darin Docker und Tailscale, kopiert diesen Ordner nach `/opt/monitoring`, erzeugt ein Grafana-Passwort und startet den Stack.

```sh
curl -fsSL https://codeload.github.com/Marcel-B/Tonwerk-AI/tar.gz/main | tar -xz --strip-components=2 -C /root Tonwerk-AI-main/deploy/monitoring
TONWERK_TARGET=mac-mini.tail1234.ts.net:8443 /root/monitoring/proxmox-lxc.sh
```

Ohne `TS_AUTHKEY` zeigt Tailscale einen Link, mit dem man den Container im Browser (auch auf dem Handy) anmeldet. Am Ende stehen Adresse und Passwort von Grafana und die Zeile für Tonwerks `appsettings.Production.json` (Schritt 3 unten). Speicher, Bridge, Größe und Name lassen sich über Umgebungsvariablen ändern (`proxmox-lxc.sh --help`). Ein zweiter Lauf findet den Container wieder, kopiert nur die Dateien neu und startet den Stack neu; `.env` und die Targets bleiben. Weitere Ziele schreibt `APP_TARGETS` aus ihren Vorlagen in `prometheus/targets/`, etwa `APP_TARGETS="tonregal=oi-o-mat.tail1234.ts.net:443 navidrome=oi-o-mat.tail1234.ts.net:4533"`; ein Ziel, das schon da ist, wird dabei ersetzt.

Mit `PVE_EXPORTER=1` beobachtet der Stack auch den Proxmox-Host und alle seine LXCs und VMs (siehe [Hosts](#hosts)):

```sh
PVE_EXPORTER=1 /root/monitoring/proxmox-lxc.sh
```

## Einrichten von Hand

1. Auf dem Proxmox einen Debian-LXC anlegen (2 GB RAM, 2 Kerne, 20 GB Platte reichen; für Docker im LXC unter *Optionen → Features* „Nesting“ und „keyctl“ einschalten), darin Docker und Tailscale installieren und `tailscale up` ausführen. Im Folgenden heißt er im Tailnet `monitoring`.
2. Diesen Ordner dorthin kopieren (oder das Repository klonen) und die Vorlagen ausfüllen:

   ```sh
   cp .env.example .env                                         # GF_SECURITY_ADMIN_PASSWORD setzen
   cp prometheus/targets/tonwerk.yml.example prometheus/targets/tonwerk.yml   # Tailscale-Name des Macs eintragen
   docker compose up -d
   ```

3. Auf dem Mac Tonwerk das Protokoll schicken lassen, in `~/Library/Application Support/YueUI/app/appsettings.Production.json`:

   ```json
   {
     "Monitoring": {
       "Loki": { "Url": "http://monitoring:3100", "Host": "mac-mini" }
     }
   }
   ```

   und neu starten: `launchctl kickstart -k gui/$(id -u)/de.bvelop.yueui`. Der LaunchAgent erreicht keine Adressen im Heimnetz (`192.168.…`), nur Tailscale-Namen und 100.x-Adressen.

4. Grafana öffnen: `http://monitoring:3000`, Anmeldung mit `admin` und dem Passwort aus `.env`. Das Dashboard **Übersicht** ist die Startseite.

Ob Prometheus den Mac erreicht, zeigt `http://monitoring:9090/targets`. Löst der Container den Tailscale-Namen nicht auf (MagicDNS im LXC aus), im Target die 100.x-Adresse des Macs eintragen und in `prometheus.yml` beim Job `apps` `tls_config: { server_name: <Mac>.<tailnet>.ts.net }` ergänzen, weil das Zertifikat auf den Namen ausgestellt ist.

## Alarme

Grafana schickt Alarme an [Onkel Bummel](https://github.com/Marcel-B/onkel-bummel), Marcels eigenen Push-Dienst (bis November 2026 an ntfy auf slipways-1), ins Topic `alarme`. Der Kontaktpunkt **onkelbummel** ist ein Webhook an `/api/v1/webhooks/grafana?topic=alarme` mit einem Publish-Token als Bearer. Onkel Bummel liest Grafanas JSON selbst: Ein feuernder Alarm wird „Alarm: <Regel>“ mit Priorität 4 (auf dem iPhone „time-sensitive“), ein vorbeigegangener „Wieder gut: <Regel>“ mit Priorität 2. Der Text sind die `summary`-Zeilen, ein Tipp öffnet Grafana. Regeln, Kontaktpunkt und Richtlinie liegen als Dateien in `grafana/provisioning/alerting/` und sind damit versioniert; in der Oberfläche stehen sie im Ordner **Alarme** und lassen sich dort nicht ändern.

In `.env`:

```sh
ONKELBUMMEL_URL=https://onkel-bummel.<tailnet>.ts.net
ONKELBUMMEL_TOKEN=ob_…               # nur für das Topic alarme
GRAFANA_URL=http://monitoring:3000/   # optional, die Adresse in den Nachrichten
```

Den Token legt man in Onkel Bummels Container an (Proxmox-CT `onkel-bummel`); er wird nur einmal angezeigt:

```sh
cd /opt/onkel-bummel/deploy
docker compose exec onkel-bummel dotnet OnkelBummel.Api.dll --create-token grafana alarme
```

`proxmox-lxc.sh` fragt beim ersten Lauf nach Adresse und Token (den Token ohne Echo) oder nimmt `ONKELBUMMEL_URL` und `ONKELBUMMEL_TOKEN` aus der Umgebung; alte `NTFY_*`-Zeilen fallen dabei weg. Fehlt eins, geht der Kontaktpunkt ins Leere; Grafana zeigt das unter *Alerting → Contact points*. In der Onkel-Bummel-App das Topic `alarme` abonnieren. Alarme kommen rund um die Uhr; Ruhezeiten regelt das Telefon. Die Nachricht nennt die Regel, die betroffene App oder Seite und einen Link zu Grafana. Ein Alarm, der weiter anliegt, kommt nach 12 Stunden noch einmal, und wenn er vorbei ist, kommt „Wieder gut“.

| Regel | Wann | Für |
|---|---|---|
| App nicht erreichbar | `up` ist 0 | 10 min; jede App aus `prometheus/targets/` und der Stack selbst |
| Sicherung zu alt | letzte erfolgreiche Sicherung über 36 h her | 30 min; jede App mit `<app>_backup_last_success_timestamp_seconds` |
| Platte fast voll | unter 10 % frei | 30 min; Tonwerks Volumes |
| Logs erreichen Loki nicht | eine App hat in 30 min Zeilen verworfen | 15 min |
| Website nicht erreichbar | `probe_success` ist 0 | 15 min |
| Zertifikat läuft ab | in weniger als 14 Tagen | 1 h |
| oi-o-mat unter Speicherdruck | macOS meldet Stufe Warnung oder kritisch, oder über 0,5 GB in 10 min neu ausgelagert (belegter Swap allein nicht: macOS hält ihn tagelang) | 10 min |
| Platte von oi-o-mat fast voll | intern oder ein externes Laufwerk (T7) unter 10 % frei | 30 min |
| Proxmox-Gast läuft nicht | ein LXC oder eine VM mit Autostart (`onboot`) läuft nicht | 10 min |
| Platte eines Proxmox-Gasts fast voll | ein LXC unter 15 % frei, auch dieser Container | 30 min |
| Viele fehlgeschlagene Anmeldungen | beim Anmeldeserver (Identity) über 20 in 15 min | sofort |
| Viele gesperrte Konten | beim Anmeldeserver über 3 Sperren in 1 h | sofort |
| Desk Buddy meldet sich nicht | 15 min keine Zustandszeile in Loki | 5 min |
| Desk Buddy mit Unterspannung | „Unterspannung!“ oder „Undervoltage detected“ in den letzten 10 min | sofort |
| Kontostand-Verlauf steht | beim Finanz-O-Mat merkt ein Konto seit 48 h keinen Kontostand mehr (`finanzomat_bankkonto_verlauf_tage` steigt nicht), obwohl sein letzter Abruf ohne Fehler war | 1 h |
| Depotwert-Verlauf steht | ebenso für ein Depot seit 96 h (am Wochenende kommen keine Kurse), außer der Depotabruf schlug fehl oder wartet auf die Freigabe in der ING-App | 1 h |

Fehlt einer App ein Messwert, schweigt die Regel für sie. Ausprobieren: unter *Alerting → Contact points* bei **onkelbummel** auf *Test*. Das kommt als „Alarm: TestAlert“ im Topic `alarme` an.

## Websites und Health-Endpunkte

Der Blackbox-Exporter fragt Adressen für Prometheus ab (Job `probes`, alle 5 Minuten): ob sie mit 2xx antworten und wann ihr Zertifikat abläuft. Die öffentlichen Seiten stehen in `prometheus/probes/websites.yml`. Apps im Tailnet, die noch kein `/metrics` haben, kommen in `prometheus/probes/health.yml` nach dem Muster von `health.yml.example`; sie bleibt wie die Targets außerhalb von Git. `proxmox-lxc.sh` schreibt sie mit `HEALTH_PROBES="identity=https://identity.<tailnet>.ts.net/health ohmventory=http://<adresse>:8080/api/health"` (die Liste ersetzt die Datei). Ohne die Datei zeigt das Feld „Health-Endpunkte“ der Übersicht „keine eingetragen“. Prometheus liest neue Dateien binnen einer Minute.

## Was die Übersicht zeigt

Ob jede App, jede Website und der Stack läuft (ein Klick auf eine App öffnet ihr Dashboard), aktive Alarme, die letzte erfolgreiche Sicherung je App, wann die Zertifikate ablaufen, Warnungen und Fehler je App aus Loki, die letzten Fehler, Speicher und CPU der App-Prozesse.

## Was das Dashboard Tonwerk zeigt

- **Jetzt:** Worker, wer den Speicher hält, wartende Aufträge, Fertige und Fehlgeschlagene der letzten 24 Stunden, freier Platz.
- **Aufträge:** laufend und wartend je Art (Song, Render, Transkription, Songtext, Fassung, Stems, Stimmentausch, Video, Cover, ACE-Step, Sprachlabor), fertig pro Stunde, mittlere Dauer (Arbeitszeit ohne Warten auf den Speicher), Fehlschläge.
- **Speicher und Server:** wer wann den Speicher hielt, freier Platz über die Zeit, Speicher des Server-Prozesses (nicht der Modelle).
- **Protokoll:** Warnungen und Fehler je Quelle über die Zeit, darunter das Protokoll aus Loki mit Filtern für Quelle, Stufe und Text. Die Quelle `update` ist das Log von `deploy/update.sh`.

Das Dashboard **Finanz-O-Mat** (`grafana/dashboards/finanzomat.json`) zeigt Erreichbarkeit, Kontoumsätze ohne Beleg, Belege mit Prüfhinweis, Alter des letzten Backups, Updates, Anfragen und Antwortzeiten, eingelesene Belege, Anmeldungen, den Kontoabruf über Enable Banking (Resttage der Bankfreigabe, letzter Abruf, Fehler, freie Abrufe, Abrufe und neue Umsätze je Bank, Anfragen an die API, Umsätze und vorgemerkte Umsätze je Konto, Tage im Verlauf von Kontostand und Depotwert, Positionen je Depot; Konten nur nach Bankname, ohne IBAN und Saldo, Depots ohne Wert und Nummer), Speicher und CPU sowie das Protokoll. Die Alarme „Kontostand-Verlauf steht“ und „Depotwert-Verlauf steht“ gehören dazu. Die App meldet sich mit `finanz-o-mat-lxc.sh monitoring <CTID>` auf dem Proxmox-Host selbst an (Ziel `prometheus/targets/finanzomat.yml`, siehe README von [finanz-O-mat](https://github.com/Marcel-B/finanz-O-mat/blob/main/deploy/proxmox/README.md#monitoring)).

Das Dashboard **fil-o-mat** (`grafana/dashboards/filomat.json`) zeigt Erreichbarkeit, Drucker je Typ und Zustand, Abgleiche mit Ergebnis und Dauer, Verbrauch und Drucke pro Tag, Spulen nach Zustand (voll, angebrochen, fast leer), Sicherung, ntfy-Meldungen, Anfragen, abgewiesene API-Schlüssel und Speicher sowie das Protokoll mit Filtern für Stufe, Quelle und Text. Drucker heißen in den Messwerten nur nach ihrem Typ. Kein Alarm für nicht erreichbare Drucker, die sind oft einfach aus. Angebunden wird es mit `deploy/proxmox/monitoring-einrichten.sh` auf dem Proxmox-Host (siehe README von [fil-o-mat](https://github.com/Marcel-B/fil-o-mat/blob/main/backend/README.md#überwachung)), das am Ende die Zeile mit `APP_TARGETS` für `proxmox-lxc.sh` nennt; danach kann sein Eintrag aus `prometheus/probes/health.yml` weg.

Das Dashboard **Identity** (`grafana/dashboards/identity.json`) zeigt den Anmeldeserver: Erreichbarkeit und `/health`, Anmeldungen nach Methode und Ergebnis, Fehlversuche und Sperren, zweiten Faktor, Registrierungen, Benutzer und Clients, Tokens nach Grant und Token-Fehler, Sicherung, Anfragen und Antwortzeiten sowie das Protokoll. Es sind nur Anzahlen, keine Konten, Adressen oder Client-IDs. Identity beantwortet `/metrics` nur auf dem eigenen Port 9464, der allein im Tailnet freigegeben ist; über Funnel kommt er nicht ins Internet (`prometheus/targets/identity.yml.example`). Angebunden wird es mit `deploy/proxmox/monitoring-einrichten.sh` aus dem Identity-Repository auf dem Proxmox-Host (siehe dessen README, Abschnitt „Überwachung“), das am Ende die `APP_TARGETS`-Zeile nennt. Der Eintrag in `prometheus/probes/health.yml` bleibt, er prüft die öffentliche Adresse.

Das Dashboard **MyJourney** (`grafana/dashboards/myjourney.json`) zeigt Erreichbarkeit, den Bestand an Orten und Reisen, offene Live-Verbindungen, Anfragen und Antwortzeiten, Datenänderungen, Nextcloud-Backups, Speicher und CPU sowie das Protokoll. Die App bindet sich über ihre Env-Variablen an (`MYJOURNEY_METRICS_ENABLED`, `MYJOURNEY_LOKI_URL`; Ziel `prometheus/targets/myjourney.yml`, siehe DEPLOY.md §8 von [MyJourney](https://github.com/Marcel-B/MyJourney/blob/main/DEPLOY.md)).

Das Dashboard **Onkel Bummel** (`grafana/dashboards/onkelbummel.json`) zeigt Erreichbarkeit, eingegangene Nachrichten nach Herkunft (API, Grafana) und Ergebnis, ungelesene und gespeicherte Nachrichten, Anhänge, Geräte und Publish-Tokens, Pushes an APNs mit Ergebnis und Dauer, wartende Pushes, Live-Verbindungen, Actions, die Hintergrund-Jobs (retention, cleanup, backup), Größe von Datenbank und Anhängen, Sicherung, Anfragen, Antwortzeiten, Serverfehler, verworfene Logzeilen und Speicher sowie das Protokoll mit Filtern für Stufe, Quelle und Text. [Onkel Bummel](https://github.com/Marcel-B/onkel-bummel) beantwortet `/metrics` nur auf Port 9464, den `tailscale serve` mit https ins Tailnet stellt; angebunden wird es mit `APP_TARGETS="onkelbummel=<name>.ts.net:9464"` für `proxmox-lxc.sh`, die Logs mit `LOKI_URL` beim Anlegen seines Containers. Alarme kommen aus den gemeinsamen Regeln (nicht erreichbar, Sicherung zu alt, Logs erreichen Loki nicht) und der eigenen Regel „Push schlägt fehl“ (`onkelbummel_push_sent_total{result="failed"}` in 30 Minuten über 0). Die kommt dann selbst nicht als Push an, steht aber im Topic `alarme`.

Das Dashboard **Slipways** (`grafana/dashboards/slipways.json`) zeigt Erreichbarkeit, den Bestand an Slipanlagen, Marinas und Pegeln (nach Quelle: eigene Daten oder OpenStreetMap), die Hintergrund-Jobs (Pegelstände, Gewässerverläufe, OSM-Import: letzter Erfolg, Läufe, Dauer, Änderungen, ausgelastetes Overpass), Anfragen und Antwortzeiten, Größe der Datenbank, Speicher, CPU und Logversand sowie das Protokoll mit Filtern für Stufe, Quelle und Text. Angebunden ist nur die Produktion slipways.de (`slipways-1`). Das Ziel legt `deploy/monitoring/add-prometheus-target.sh` an, die Logs richtet `deploy/lxc/setup-loki.sh` ein, beide im [Slipways-Repo](https://github.com/Marcel-B/Slipways/blob/master/deploy/README.md#überwachung).

Prometheus behält 90 Tage (`PROMETHEUS_RETENTION`), Loki 30 Tage (`loki/loki.yml`), die Ausgabe jedes Containers höchstens dreimal 10 MB (`x-logging` in `docker-compose.yml`).

## Wie viel ist das?

Für eine Handvoll Apps (Tonwerk, eine Buchhaltung, eine Reise-App) braucht der Stack zusammen etwa 600 MB bis 1 GB Arbeitsspeicher und wenig CPU; Prometheus und Loki sind für Tausende Ziele gebaut. Jede App kostet nur ihre Zeilen und ein paar hundert Messreihen. 2 GB RAM für den Container lassen Luft.

## Hosts

Das Dashboard **Hosts** (`grafana/dashboards/hosts.json`) zeigt oi-o-mat und jeden Proxmox-Host in einer eigenen Zeile (pve, nuc; jeder Eintrag in `prometheus/pve/` kommt von selbst dazu, Name aus `pve_node_info`, Auswahl oben über „Proxmox-Host“); ein Klick auf `oi-o-mat` oder `proxmox` in der Übersicht führt dorthin.

- **oi-o-mat:** Speicher (belegt laut macOS, fest, komprimiert, Swap) mit einem Band darunter, wer ihn hält (Tonwerks `tonwerk_memory_holder` und die Modelle, die die LLM-Schranke für Apps geladen hat), Speicherdruck, CPU, Platten (intern und T7), Netz. Die Zahlen liefert node_exporter, den `bin/node-exporter on` im scripts-Repo auf oi-o-mat einrichtet (nur `127.0.0.1:9100`, ins Tailnet per `tailscale serve --https=9100`); Ziel nach `prometheus/targets/oi-o-mat.yml.example`.
- **Proxmox:** Host, Speicher, CPU und Platte je Gast, Speicherpools, eine Tabelle der Gäste mit Autostart. Die Zahlen liefert der pve-Exporter im Stack (Dienst `pve-exporter`, Profil `pve`, Job `proxmox`). `proxmox-lxc.sh` legt dafür mit `PVE_EXPORTER=1` auf dem Host den Benutzer `monitoring@pve` an, gibt ihm und seinem Token `exporter` (privilege separated) nur die Rolle `PVEAuditor` (lesen), schreibt das Token in `pve.yml` im Container (Modus 600, in `.gitignore`, nie ausgegeben, auf dem Host nicht aufbewahrt), trägt den Host in `prometheus/pve/proxmox.yml` ein und schaltet das Profil in `.env` ein (`COMPOSE_PROFILES=pve`). Der Exporter hat keinen Port nach außen, nur Prometheus erreicht ihn; er fragt den Host im Heimnetz (Proxmox' eigenes Zertifikat, daher `verify_ssl: false`). Widerrufen: in Proxmox unter *Datacenter → Permissions → API Tokens*, danach `pve.yml` im Container löschen. Ein zweiter Proxmox-Host bekommt auf seinem System einen eigenen Benutzer und Token, ein eigenes Modul in `pve.yml` und ein zweites Ziel mit `__param_module` in `prometheus/pve/proxmox.yml` (siehe die beiden `.example`-Dateien). Dieselbe Gast-ID darf auf beiden Hosts vorkommen; Regeln und Dashboard trennen sie über `instance`.

## LLM-Schranke

Das Dashboard **LLM-Schranke** (`grafana/dashboards/llm-gate.json`) zeigt die gemeinsame Warteschlange vor LM Studio auf oi-o-mat (scripts-Repo, `lib/llm-gate`): was wartet und warum (Tonwerk arbeitet, kein Speicher, angehalten, andere davor), Wartezeit und Dauer je App, Ergebnisse, geladene Modelle mit RAM, Laden und Entladen mit Grund, darüber Tonwerks Speicherhalter, und ihr Protokoll aus Loki. Die App steht in den Messwerten der Schranke im Label `client`, weil `app` das Label des Targets ist (`llm-gate`). Ziel nach `prometheus/targets/llm-gate.yml.example`, Logs über `loki.url` in der Konfiguration der Schranke (scripts, `docs/llm-gate.md`).

## img-o-mat

Das Dashboard **img-o-mat** (`grafana/dashboards/img-o-mat.json`) zeigt den Bilddienst im Proxmox-Container (Repository Marcel-B/img-o-mat), der auf oi-o-mat malen lässt: ob er und oi-o-mat antworten, was gerade malt und wartet, Bilder je App und Modell, Mal- und Wartezeit, Ergebnisse außer fertig (gescheitert, vom Inhaltsfilter zurückgehalten, abgebrochen), Fehler auf dem Weg zu oi-o-mat, Downloads, Anfragen je Route, daneben was vor der LLM-Schranke wartet, und sein Protokoll aus Loki. Wie bei der Schranke steht die App im Label `client`. Ziel nach `prometheus/targets/img-o-mat.yml.example`; die Logs schickt img-o-mat, wenn es mit `LOKI_URL=http://monitoring:3100 deploy/to-proxmox.sh` eingerichtet ist. Alarme braucht es keine eigenen: „App nicht erreichbar“ und „Logs erreichen Loki nicht“ gelten für jedes Ziel.

## Tonregal und Navidrome

Das Dashboard **Tonregal** (`grafana/dashboards/tonregal.json`) zeigt die Musikbibliothek auf oi-o-mat (Repository Marcel-B/Tonregal) und das Navidrome daneben: ob beide antworten, ob die T7 eingehängt ist, Titel und Größe der Library, die Inbox (wartend und je Ergebnis), Übergaben von Tonwerk, MusicBrainz-Anfragen und Drosselung, den Rückstand der Analyse, Scans, Backups, Navidromes Bestand, Scans, Speicher und CPU (Navidrome 0.64 meldet keine Anfragen), und Tonregals Protokoll aus Loki. Navidrome hat kein eigenes Dashboard; in der Übersicht führt es hierher. Ziele nach `prometheus/targets/tonregal.yml.example` (über Tailscale Serve, https) und `navidrome.yml.example` (Port 4533, http). Tonregal schaltet `/metrics` und den Versand an Loki in seiner `appsettings.Production.json` ein (Tonregal-README, „Überwachung“), Navidrome über `[Prometheus]` in der `navidrome.toml`, die `setup-navidrome.sh` schreibt. Tonregals `deploy/monitoring-einrichten.sh` erledigt die Seite auf oi-o-mat und nennt am Ende den Aufruf von `proxmox-lxc.sh` mit beiden Zielen. Navidromes eigenes Log bleibt auf oi-o-mat. Eigene Alarme braucht es keine: „App nicht erreichbar“, „Backup zu alt“ (`tonregal_backup_last_success_timestamp_seconds`) und „Logs erreichen Loki nicht“ gelten schon.

## Gitea

Das Dashboard **Gitea** (`grafana/dashboards/gitea.json`) zeigt den eigenen Git-Server im Heimnetz: ob er antwortet, Repositories, Spiegel, Benutzer und Organisationen, offene und geschlossene Issues, Releases, Anhänge, Sterne, Webhooks und ihre gespeicherten Auslieferungen, SSH-Schlüssel und OAuth-Anwendungen über die Zeit, Speicher, CPU, Goroutinen und offene Dateien des Prozesses, darunter sein Protokoll, sobald Logs mit `app="gitea"` in Loki ankommen. Gitea zählt seine Zahlen bei jeder Abfrage in der Datenbank nach; Anfragen und Antwortzeiten meldet es nicht.

Gitea hat `/metrics` eingebaut, aber aus. In seiner `app.ini` (bei Docker `/data/gitea/conf/app.ini`, sonst meist `/etc/gitea/app.ini`):

```ini
[metrics]
ENABLED = true
TOKEN = <ein langer Zufallswert, etwa aus openssl rand -hex 32>
```

und Gitea neu starten. Ohne `TOKEN` sähe jeder im Heimnetz die Zahlen. Weil `file_sd` keinen Token pro Ziel tragen kann, hat Gitea in `prometheus.yml` einen eigenen Job `gitea` (Ziele in `prometheus/gitea/*.yml`, Token in `prometheus/gitea.token`, beide außerhalb von Git); Übersicht und der Alarm „App nicht erreichbar“ schließen ihn ein, eigene Alarme braucht es keine. Auf dem Proxmox-Host schreibt `proxmox-lxc.sh` beides und fragt den Token ohne Echo ab:

```sh
GITEA_TARGET=<Adresse von Gitea>:3000 /root/monitoring/proxmox-lxc.sh
```

Ob es klappt, zeigt `http://monitoring:9090/targets` beim Job `gitea`; von Hand im Container: `curl -s -H "Authorization: Bearer $(cat /opt/monitoring/prometheus/gitea.token)" http://<Adresse>:3000/metrics | grep ^gitea_repositories`. Liegt Gitea in einem anderen Subnetz als der Container, muss der Router zwischen beiden vermitteln; antwortet `curl` nicht, liegt es daran oder an einer Firewall, nicht an Gitea.

Gitea selbst schickt nichts an Loki und schreibt mit `[log] MODE = console` nur ins Journal. Grafana Alloy in Giteas Container liest dort `gitea.service` (`gitea/config.alloy`) und schickt es wie der Desk Buddy über das Push-Tor (Port 3101, Benutzer `gitea`), mit den Labels `app="gitea"`, `host`, `source` und `level` (aus Giteas `[I]`, `[W]`, `[E]` …). Die erfolgreichen Abfragen des Actions-Runners (`DROP_POLLER`, alle 15 s, sonst fast das ganze Log) bleiben draußen; scheitert eine, kommt sie an. Auf dem Proxmox-Host, der beide Container hat:

```sh
GITEA_CT=118 MONITORING_CT=110 /root/monitoring/gitea-alloy.sh
```

Das Skript installiert Alloy aus Grafanas apt-Quelle, holt einmal ein Passwort von `loki-push-user.sh gitea` (`/etc/alloy/loki-push.password`, nur für root und alloy lesbar) und schreibt die Konfiguration; ein zweiter Lauf behält das Passwort (`--new-password` macht ein neues). Gitea muss dafür nicht neu starten.

## Desk Buddy und andere Geräte im Heimnetz

Der Desk Buddy (ein Raspberry Pi am Schreibtisch, im WLAN, nicht im Tailnet) schickt sein Log an Loki: eigene Meldungen, Kernel-Warnungen, Unterspannung und alle 5 Minuten eine Zustandszeile mit Temperatur, Kernspannung, WLAN und Last. Er hat kein `/metrics`; das Dashboard **Desk Buddy** (`grafana/dashboards/deskbuddy.json`) liest alles aus diesen Zeilen: ob er lebt, Temperatur, Spannung, WLAN und Last über die Zeit, Unterspannung und Starts der letzten 24 Stunden, Warnungen und Fehler und das Protokoll mit Filtern für Stufe, Quelle (`app`, `kernel`) und Text. Dazu kommen die Alarme „Desk Buddy meldet sich nicht“ und „Desk Buddy mit Unterspannung“.

Geräte außerhalb des Tailnets kommen nicht über Lokis Port 3100, sondern über das **Push-Tor** `loki-push` (nginx, Port 3101): es lässt nur `POST /loki/api/v1/push` durch und nur mit Passwort (Basic Auth); lesen geht weiter nur über Grafana. Es hat seine eigene Bindeadresse `LOKI_PUSH_BIND` (Vorgabe alle Schnittstellen), bleibt also im Heimnetz erreichbar, auch wenn `BIND_ADDRESS` den Rest aufs Tailnet beschränkt. Ein Passwort für ein Gerät legt `loki-push-user.sh` im Container an, auf dem Proxmox-Host etwa:

```sh
pct exec <CTID> -- /opt/monitoring/loki-push-user.sh deskbuddy      # neues Passwort, nur jetzt angezeigt
pct exec <CTID> -- /opt/monitoring/loki-push-user.sh --remove deskbuddy
```

Es steht nur als Hash in `loki-push/htpasswd` (außerhalb von Git; `proxmox-lxc.sh` lässt die Datei bei einem neuen Lauf stehen). nginx liest sie bei jeder Anfrage, ein neues Passwort braucht keinen Neustart. Beim Desk Buddy in der `config.toml`:

```toml
[loki]
url = "http://<LAN-IP des Containers>:3101"
user = "deskbuddy"
password = "…"      # auf dem Pi eintragen
```

Im Heimnetz geht das Passwort unverschlüsselt über das WLAN. Wer TLS will, leitet einen Namen im eigenen Reverse-Proxy (etwa `loki.idsrv.info`) auf `http://<Container>:3101` weiter; das Tor bleibt dasselbe. Zeitstempel bis 7 Tage zurück nimmt Loki an (`reject_old_samples_max_age`), so kommt ein Puffer nach einem Ausfall noch an.

## Weitere Apps anbinden

Jede App, die einen Endpunkt im Prometheus-Format hat, ist eine Datei in `prometheus/targets/`; Prometheus liest neue Dateien innerhalb einer Minute ohne Neustart:

```yaml
# prometheus/targets/module-o-mat.yml
- targets: [module-o-mat.example.ts.net:8080]
  labels:
    app: module-o-mat
    __scheme__: http          # https, wenn sie hinter tailscale serve liegt
    __metrics_path__: /metrics
```

Für .NET-Apps ist das am einfachsten mit [prometheus-net](https://github.com/prometheus-net/prometheus-net) oder dem Prometheus-Exporter von OpenTelemetry. Logs schickt eine App an `http://monitoring:3100/loki/api/v1/push`, am besten mit dem Label `app` wie im Target, damit Messwerte und Zeilen in Grafana zusammenpassen; für .NET etwa mit Serilog und `Serilog.Sinks.Grafana.Loki`. Ein eigenes Dashboard ist eine weitere JSON-Datei in `grafana/dashboards/`; seine `uid` ist der Wert des Labels `app`, dann führt die Übersicht dorthin. Meldet die App `<app>_backup_last_success_timestamp_seconds` (Unixzeit der letzten erfolgreichen Sicherung), wacht der Alarm „Sicherung zu alt“ auch über sie.

## Sicherheit

Prometheus, Loki und Grafana haben außer dem Grafana-Login keine Anmeldung; nur das Push-Tor für Geräte im Heimnetz (Port 3101) verlangt ein Passwort. Der Blackbox-Exporter hat keinen eigenen Port nach außen, nur Prometheus erreicht ihn. Im Heimnetz und Tailnet ist das in Ordnung; wer die Ports nur im Tailnet will, setzt in `.env` `BIND_ADDRESS` auf die Tailscale-Adresse des Containers. Tonwerks `/metrics` ist wie der Rest von Tonwerk ohne Login im Tailnet erreichbar; es enthält keine Titel, Texte oder Schlüssel, nur Zahlen.
