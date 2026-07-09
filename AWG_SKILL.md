# AmneziaWG Full Stack Skill (Ubuntu 24.04 + Windows Agent)

## Architecture (working, port 443)

```
[Internet] ←UDP:443→ [awg0 @ Ubuntu 24.04, type amneziawg] ←TUN 10.99.99.0/24→ [Windows Agent .exe]
                     nginx :8585 SSL + basic-auth → FastAPI :8586 (main.py + awg_manager.py)
                     heartbeat :8585 (auth off) ← agent (30s)
```

**Principles:**
- ONLY AmneziaWG (`awg`, `amneziawg`, `awg-quick`). NEVER `wg`/`wireguard`.
- **I1 applies ONLY via `awg-quick up` (setconf).** Module 1.0.0 (kernel 6.8.0-134) REJECTS
  `awg set awg0 i1 <b 0x...>` inline ("Invalid argument"). Apply numeric params (jc/jmin/jmax/s1-s4/h1-h4)
  via `awg set`, write I1 to awg0.conf, then `awg-quick down awg0; awg-quick up /etc/amnezia/amneziawg/awg0.conf`
  (setconf accepts I1=<b 0x...> from file). NEVER `awg set i1`. NEVER `awg setconf` directly.
- AllowedIPs server = `/32,/128`; client = `/24,/64`. Client Address = `/24` (Windows needs connected route).
- amneziawg-go STRICTLY v0.2.19, Go 1.24.4. Build agent: `GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags=-s -w`.
  GOPROXY default works IF DNS resolves github (see DNS note). Modules cache in /root/go/pkg/mod.
- Heartbeat agent → `https://IP:8585/api/agents/heartbeat` (NOT :80). nginx: `location = /api/agents/heartbeat { auth_basic off; }`.
- Web panel: `index()` sends `Cache-Control: no-store`; `loadStatus()` in try/catch shows `● Error:`. Browser auto-sends basic-auth after popup; user must Ctrl+Shift+R to drop cached page.
- SSH agent: password-only (`golang.org/x/crypto/ssh`), generated per-agent via `secrets.token_urlsafe(16)`.
- I1 MUST NOT be empty (tunnel won't come up) — DEFAULT_I1 from amneziawg_v2.0-install-SRC
  (`<b 0x0844818...fafe25>` special AmneziaWG string, pre-filled in prompt).
- AmneziaWG kernel module build (`make dkms-install`, v1.0.0) — SOURCE ONLY from github, NO PPA.
  Works on kernel 6.8.0-134 (verified). Module registers type `amneziawg` (NOT `awg`) —
  create with `ip link add dev awg0 type amneziawg`. `ip link help` lists neither — don't gate on it.
  `awg0.conf` must NOT have empty `I2=`/`I3=` etc (module v1.0.0 rejects `Line unrecognized`) —
  write I2-I5 only if set (`${VAR:+I2 = $VAR}`).
- Install-time questions identical to amneziawg_v2.0-install-SRC: Public IP (auto), interface,
  awg0 name, Server IPv4/IPv6, Port, DNS1/DNS2, AllowedIPs, Keepalive (default 15), Jc/Jmin/Jmax,
  S1-S4, I1 (pre-filled default hex), I2-I5 (Enter=empty), **H1-H4 (ASKED, pre-filled with RANDOM
  non-overlapping ranges like your script)**. Random ranges generated before prompt (shuf/$RANDOM,
  segments H1∈[5,1e8], H2∈[1e8+1,2e8], H3∈[2e8+1,3e8], H4∈[3e8+1,4e8]). Applied via `awg set` + written to awg0.conf.
- **DNS:** systemd-resolved stub (127.0.0.53) may fail to resolve github.com → `go mod download`
  hangs forever → agent never builds (status "building" stuck). FIX: overwrite `/etc/resolv.conf`
  with public resolvers (`nameserver 1.1.1.1` / `nameserver 8.8.8.8`). Script does this automatically.
- WEB_PASS saved to `/etc/amnezia/amneziawg/params` + htpasswd `-bc`. Manual reset:
  `htpasswd -bc /etc/nginx/.htpasswd admin "NEWPASS" && nginx -s reload`.

## Deploy (new server)

```bash
scp awg-manager.sh root@NEW_SERVER:/root/
ssh root@NEW_SERVER
bash awg-manager.sh   # asks Server IP, ports, obfuscation (defaults OK), panel login/pass
```

`awg-manager.sh` is the MAIN installer (~5200 lines). It embeds all working files (main.py, awg_manager.py,
build_agent.py, index.html, agent_src/*) via heredoc and writes them to `/opt/awg-web/` in
`install_web_panel_files()`. The `reference/` folder mirrors those files for editing convenience — edit INSIDE the script.

Script flow: apt+dkms+nginx+python, Go 1.24.4, AmneziaWG (build from source, kernel 6.8.0-134),
awg0 (`ip link add type amneziawg` + `awg set` numeric + awg0.conf + `awg-quick down; up` for I1),
persist `awg-quick@awg0`, web panel, venv+FastAPI, systemd awg-web, nginx :8585 SSL + basic-auth +
heartbeat-off, htpasswd, DNS public resolvers, enable services.

## API (FastAPI :8586)

| Method | Path | Auth | Desc |
|--------|------|------|------|
| GET | `/` | basic | Web panel |
| GET | `/api/status` | basic | server + clients |
| POST | `/api/clients` | basic | `{"name":...}` create |
| DELETE | `/api/clients/{n}` | basic | revoke + rm files |
| GET | `/api/clients/{n}/config/download` | basic | .conf |
| POST | `/api/clients/{n}/agent/build` | basic | build .exe (~60s async) |
| GET | `/api/clients/{n}/agent/download` | basic | .exe |
| GET | `/api/clients/{n}/agent/ssh` | basic | SSH creds |
| POST | `/api/clients/{n}/agent/share` | basic | **3-min one-time token link** |
| GET | `/api/agentlink/{token}` | none | one-time download (temp copy deleted after) |
| POST | `/api/agents/heartbeat` | none | agent heartbeat |

## Secure download links (user requirement)

`/api/clients/{n}/agent/share` → token (180s) + temp copy `/tmp/agent_dl_{token}.exe` →
returns `https://IP:8585/api/agentlink/{token}`. One-time: serves, deletes token + temp file (2s Timer).
Original `.exe` untouched. Button 🔗 in UI copies link to clipboard.

## Console menu (awg-manager.sh → manageMenu)

`bash /root/awg-manager.sh` opens a 14-item menu. All items WORK (fixed:
`newClient: command not found`, wrong AWG status, empty revoke list).

- AWG status shown via `ip -br link show awg0 | grep UP` (NOT `systemctl is-active awg0`
  — awg0 is an interface, not a unit; `awg-quick@awg0` is the unit).
- Clients managed via FastAPI, NOT grep awg0.conf. Menu calls API with curl (basic-auth):
  - `printClients()` — fills `CLIENT_NAMES` from `GET /api/status`, prints numbered `1) name`...
  - `selectClient()` — reads a number → `CLIENT_SEL`
  - `api_ask_creds()` — gets pass from `$AMNEZIAWG_DIR/params` (WEB_PASS) or asks once
  - `api_get/post/del()` — curl wrappers with `-u "$WEB_USER_CACHE:$WEB_PASS_CACHE" -k`
- Menu items use number selection (no manual name typing):
  `1) newClient` `2) listClients(printClients)` `3) revokeClient(printClients+selectClient)`
  `4) showClientQR(printClients+selectClient, qrencode ANSIUTF8)` `5) changeIParams`
  `6) manage_web_panel` `7) manage_build_agent(printClients+selectClient)` `8) change_web_password`
  `9) change_web_port` `10) manage_certificate` `11) manage_restart` `12) manage_logs`
  `13) manage_backup` `14) manage_uninstall` `0) Exit`
- `source awg-manager.sh` does NOT launch menu (guard `BASH_SOURCE[0]==${0}` at end) —
  only `bash awg-manager.sh` runs it. Lets you test functions individually.
- `revokeClient`/`showClientQR`/`manage_build_agent` call `printClients`+`selectClient`
  (pick by digit), never ask name manually.

## Verify

1. `awg show awg0` → Jc/Jmin/Jmax/S1-S4/**H1-H4**/**I1** visible, peers, `latest handshake < 1m` after agent runs
2. `ip -br link show awg0` → UP
3. Browser `https://IP:8585/` → login → **Ctrl+Shift+R** → `● Online - IP:443`
4. Create client → Build agent → wait ~60s (building→success) → download .exe via token link → run on Windows → handshake appears
5. `bash -c "echo > /dev/tcp/10.99.99.X/22"` → port 22 OPEN (agent SSH alive)
6. `grep heartbeat /var/log/nginx/access.log | tail` → `POST .../api/agents/heartbeat ... 200`

## Pitfalls

- NEVER change ListenPort without asking (user sensitive to port changes).
- NEVER `awg set awg0 i1` (module rejects → "Invalid argument"). Use `awg-quick down; awg-quick up` for I1.
- NEVER leave basic-auth on `/api/agents/heartbeat` (EOF).
- ALWAYS `no-store` in `index()` (browser caches "Checking..." forever otherwise).
- I1 MUST NOT be empty (tunnel won't come up).
- `make dkms-install` builds from source on 6.8.0-134 — works (verified). `ip link help` does NOT list
  `awg`/`amneziawg` but `ip link add dev awg0 type amneziawg` works — never gate on `ip link help`.
- DNS: systemd-resolved stub may fail to resolve github → agent build hangs. Script sets public
  resolvers (1.1.1.1/8.8.8.8) — do NOT remove.
- H1-H4 ARE asked at install (random ranges pre-filled), not silently auto-generated.
- Don't persist real passwords/keys to chat or memory.
- After reboot: `awg-quick@awg0` + `awg-web` + `nginx` all enabled → auto-recover.
