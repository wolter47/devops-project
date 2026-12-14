# Self-hosted setup

Een self-hosted omgeving van acht Docker-containers achter een Traefik reverse
proxy, publiek bereikbaar via HTTPS zonder dat er één poort op de host
openstaat. Een push naar `master` rolt de boel uit, elke nacht vertrekt er een
versleutelde backup.

Draait het? Dan staat de volledige toelichting met schema op
`https://info.<jouw domein>`. Deze README gaat enkel over het opzetten en
draaiend houden.

---

## Quickstart

### Wat je nodig hebt

- Een Linux-host met Docker Engine en de Compose-plugin (v2)
- Een domein waarvan de nameservers bij Cloudflare staan
- Een Cloudflare Tunnel met zijn token
- Een Cloudflare API-token met `Zone:Read` en `DNS:Edit` op die ene zone
- Een tweede schijf of mount voor de backups, los van de schijf met je data

### 1. Clonen

De Skinport-app is een submodule, dus die moet mee:

```bash
git clone --recurse-submodules https://github.com/wolter47/devops-project.git
cd devops-project
```

Vergeten? `git submodule update --init --recursive`.

### 2. Het proxy-netwerk aanmaken

Elke stack verwijst naar `proxy` als een `external` netwerk. Dat bestaat niet
vanzelf, en zonder dit netwerk start er niets:

```bash
docker network create proxy
```

### 3. Secrets invullen

Geen enkel wachtwoord staat in deze repo. Kopieer de voorbeelden en vul ze aan:

```bash
cp env.example .env
cp vaultwarden/env.example vaultwarden/.env
cp API-skinport/env.example API-skinport/.env
cp backup/env.example backup/.env
printf 'CLOUDFLARE_TUNNEL_TOKEN=\n' > cloudflared/.env
```

Wat er ingevuld moet worden:

| Bestand             | Variabele                               | Waar je het vandaan haalt                   |
| ------------------- | --------------------------------------- | ------------------------------------------- |
| `.env`              | `DOMAIN`                                | Je domeinnaam, zonder subdomein             |
| `.env`              | `ACME_EMAIL`                            | Adres voor verlooprappels van Let's Encrypt |
| `.env`              | `CF_DNS_API_TOKEN`                      | Cloudflare → My Profile → API Tokens        |
| `cloudflared/.env`  | `CLOUDFLARE_TUNNEL_TOKEN`               | Het token van je tunnel                     |
| `vaultwarden/.env`  | `VAULTWARDEN_ADMIN_TOKEN`               | `openssl rand -base64 48`                   |
| `API-skinport/.env` | `MYSQL_ROOT_PASSWORD`, `MYSQL_PASSWORD` | `openssl rand -base64 24`                   |
| `API-skinport/.env` | `SCANNER_TOKEN`                         | `openssl rand -hex 32`                      |
| `backup/.env`       | `BORG_REPO`                             | Pad waar de backups bewaard worden          |

`COMPOSE_PROJECT_NAME` staat al ingevuld in `env.example` en laat je het best
staan: die naam is het prefix van al je volumes en containers, en de
backupscripts zoeken de containers ermee op. Verhuist de map ooit en staat dit
er niet in, dan begin je met lege volumes.

In `backup/.env` is `BORG_REPO` het enige dat je moet invullen; alles wat je
daar niet zet, heeft een werkende default in `backup/lib.sh`.

### 4. Basic auth aanmaken

Voor het Traefik-dashboard en de Skinport-app. Het commando staat ook in
`traefik/users.example`:

```bash
docker run --rm httpd:2.4-alpine htpasswd -nbB <naam> '<JOUW-WACHTWOORD>' > traefik/users
```

### 5. De tunnel routeren

In Cloudflare Zero Trust → Networks → Tunnels → jouw tunnel → **Public
Hostname** voeg je per dienst een hostname toe: `info`, `vault`, `jellyfin`,
`skinport` en `traefik`. Allemaal met dezelfde origin:

- Type **HTTPS**, URL `traefik:443`

Waarom HTTPS en niet gewoon poort 80: Traefik stuurt alle platte HTTP door naar
HTTPS, dus een origin op poort 80 levert een redirect-lus op. De
certificaatcontrole staat uit omdat cloudflared het certificaat tegen de
containernaam `traefik` zou houden in plaats van tegen je domein.

Deze routes staan in het Cloudflare-dashboard en niet in deze repo. Het is het
enige stuk configuratie dat niet in versiebeheer zit.

### 6. Starten

```bash
docker compose up -d
docker compose ps
```

De eerste start duurt even: Traefik vraagt een wildcard-certificaat aan via de
DNS-01-challenge en wacht tot het TXT-record doorgegeven is. Loopt dat mis, kijk
dan eerst in `docker compose logs traefik`. Aan het testen? Zet dan tijdelijk de
`caserver`-regel in `traefik/docker-compose.yml` aan, zodat je niet tegen de
rate limits van Let's Encrypt loopt.

### 7. Media toevoegen

Jellyfin leest `jellyfin/media/`, read-only gemount. Noem je bestanden
`Titel (Jaar).mkv`, dan vindt TheMovieDb ze vanzelf. Wil je je media elders
hebben staan, pas dan die ene regel in `jellyfin/docker-compose.yml` aan.

### 8. Backups aanzetten

Controleer in `backup/.env` minstens `BORG_REPO` (waar de backups bewaard
worden) en `COMPOSE_DIR` (waar de stack draait; moet overeenkomen met
`DEPLOY_DIR` in de workflow). Het installatiescript doet de rest: pakketten,
wachtwoordzin, repository en systemd-timers.

```bash
sudo ./backup/install.sh
sudo systemctl start borg-backup.service
sudo ./backup/restore-test.sh
```

**Bewaar de wachtwoordzin en `/etc/borg/key-export.txt` buiten deze server.**
Raak je die kwijt, dan zijn al je backups permanent onleesbaar. Zet ze niet in
Vaultwarden: die draait op de machine die je ermee moet kunnen herstellen.

Vul ook `HEALTHCHECK_URL` in met een monitor (healthchecks.io of iets
gelijkaardigs). Zonder die URL faalt een backup geluidloos en zie je het pas als
je zelf `journalctl -u borg-backup` opent.

### 9. De deploy-pipeline (optioneel)

Registreer een self-hosted runner via GitHub → Settings → Actions → Runners, als
een gebruiker die in de `docker`-groep zit, en installeer hem als service met
`./svc.sh install`. Daarna rolt elke push naar `master` de stack uit. Staat de
stack ergens anders dan `/srv/devops-project`, pas dan `DEPLOY_DIR` bovenin
`.github/workflows/deploy.yml` aan — én `COMPOSE_DIR` in `backup/.env`.

---

## Hoe het in elkaar zit

Kort. Het volledige verhaal met schema staat op `https://info.<jouw domein>`.

**Geen open poorten.** `cloudflared` bouwt de verbinding van binnen naar buiten
op. Er is dus niets om op aan te kloppen; een poortscan levert niets op.

**Eén stack per map.** Elke dienst heeft zijn eigen map met compose-file en
`.env`. De root-`docker-compose.yaml` plakt ze met `include` aan elkaar.

**TLS.** Traefik vraagt één wildcard-certificaat aan via de DNS-01-challenge.
Een nieuwe dienst heeft daardoor genoeg aan een Traefik-label, zonder eigen
certificaataanvraag.

**Netwerken.** `proxy` verbindt Traefik met wat publiek mag zijn. `dbnet` is
`internal`: de databases kunnen het internet niet op en zijn van buitenaf niet
bereikbaar. `default` dient enkel voor uitgaand verkeer van de scanner.

**Authenticatie.** Vaultwarden en Jellyfin regelen hun eigen gebruikers. De
Skinport-app en het Traefik-dashboard zitten achter basic auth van de proxy.

**Backup.** `borg` maakt elke nacht een versleuteld archief op een tweede
schijf: een `mysqldump`, consistente kopieën van de SQLite-databases van
Vaultwarden en Jellyfin, de volumes met de certificaten en de gebruikersdata, en
de zes bestanden die nergens anders bestaan — vier `.env`-bestanden,
`traefik/users` en `backup/.env` zelf. De media gaat er bewust niet in. Elke
week controleert een tweede timer de repository en zet hij het laatste archief
echt terug om te zien of het werkt.

---

## Dagelijks gebruik

| Wat                                    | Commando                                   |
| -------------------------------------- | ------------------------------------------ |
| Status van alles                       | `docker compose ps`                        |
| Logs van één dienst                    | `docker compose logs -f jellyfin`          |
| Eén dienst herstarten                  | `docker compose restart vaultwarden`       |
| Alles bijwerken na een versiewijziging | `docker compose up -d`                     |
| Backup nu draaien                      | `sudo systemctl start borg-backup.service` |
| Wanneer draait de volgende?            | `systemctl list-timers 'borg-*'`           |
| Backuplog bekijken                     | `journalctl -u borg-backup -n 50`          |
| Archieven bekijken                     | `sudo ./backup/borgctl.sh list`            |
| Restore testen                         | `sudo ./backup/restore-test.sh`            |
| Vastgelopen borg-lock opruimen         | `sudo ./backup/borgctl.sh break-lock`      |

Een nieuwe dienst toevoegen: maak een map met een `docker-compose.yml`, hang de
container aan het `proxy`-netwerk, geef hem een `traefik.http.routers.*`-label,
en voeg de map toe aan de `include` in `docker-compose.yaml`. Heeft de dienst
secrets, zet ze dan in een `.env` naast de compose-file en voeg dat bestand toe
aan de controlestap in de workflow. Heeft hij data die je niet kwijt wil, voeg
het volume dan ook toe aan `SOURCES` in `backup/backup.sh`.

---

## Structuur

```
docker-compose.yaml      include van alle stacks
.github/workflows/       deploy-pipeline
backup/                  backupscripts, restore-test, systemd-units
cloudflared/             tunnel naar Cloudflare
traefik/                 reverse proxy, TLS, basic auth
static/html/             de infopagina (nginx)
vaultwarden/             wachtwoordmanager
jellyfin/                mediaserver
API-skinport/            eigen app, git submodule
```

Elke map met secrets heeft een `env.example` ernaast; het echte bestand staat in
`.gitignore` en blijft op de server. Een deploy raakt die bestanden niet aan.

---
