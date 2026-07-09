# PROMPT: AmneziaWG Full Stack Project (Ubuntu 24.04 + Windows Agent)

## ⚠️ ЖЁСТКИЕ НЕПРИКАСАЕМЫЕ CONSTRAINTS (выстраданы часами отладки)

### Constraint 1: ТОЛЬКО AmneziaWG, НИКАКОГО WireGuard
Нигде не используй `wg`, `wg-quick`, `wireguard`. Только `awg`, `amneziawg`, `awg-quick`.

### Constraint 2: I1 применяется ТОЛЬКО через `awg-quick up` — НЕ через `awg set i1`
Модуль AmneziaWG 1.0.0 (kernel 6.8.0-134) ПРИНИМАЕТ I1 только через `awg setconf`
(который вызывается внутри `awg-quick up`). Команда `awg set awg0 i1 <b 0x0844...>`
НАПРЯМУЮ ОТВЕРГАЕТСЯ с "Invalid argument" (модуль не парсит hex-string inline).
**РАБОЧИЙ ПАТТЕРН** (в скрипте `awg-manager.sh`):
1. `ip link add dev awg0 type amneziawg` — создать интерфейс
2. `awg set awg0 jc/jmin/jmax/s1-s4/h1-h4 ...` — применить числовые параметры (работает)
3. записать `awg0.conf` (с I1 = <b 0x0844...>, H1-H4, Jc/S и т.д.)
4. `awg-quick down awg0 2>/dev/null || true` — снести (иначе "already exists")
5. `awg-quick up /etc/amnezia/amneziawg/awg0.conf` — применит I1 через setconf
   (модуль принимает I1=<b 0x...> из файла)
6. `cp awg0.conf /etc/wireguard/awg0.conf && systemctl enable awg-quick@awg0` — персистентность
НЕ вызывать `awg set i1` — падает. `awg setconf` напрямую тоже не использовать
(пусть им управляет `awg-quick up`).

### Constraint 3: AllowedIPs — только подсеть туннеля
Сервер `awg0.conf`: `AllowedIPs = 10.99.99.2/32,fd42:42:42::2/128` (для каждого пира /32,/128).
Клиент `.conf`: `AllowedIPs = 10.99.99.0/24, fd42:42:42::/64` (весь туннель).

### Constraint 4: Address клиента = /24, НЕ /32
`Address = 10.99.99.2/24, fd42:42:42::2/64`. Windows не создаёт connected route для /32.

### Constraint 5: amneziawg-go строго v0.2.19 + Go 1.24.4
`build_agent.py` принудительно перезаписывает go.mod с `v0.2.19`.
Go на сервере = 1.24.4 (`wget https://go.dev/dl/go1.24.4.linux-amd64.tar.gz`).
Сборка агента (внутри build_agent.py):
`GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags=-s -w -o NAME.exe .`
GOPROXY по умолчанию (proxy.golang.org) — работает, если DNS резолвит github
(см. Constraint 12). Модули кэшируются в /root/go/pkg/mod после первой сборки.

### Constraint 6: Heartbeat агента — ТОЛЬКО `https://IP:8585/api/agents/heartbeat`
`build_agent.py` формирует `https://%s:8585/api/agents/heartbeat` + `crypto/tls`
с `InsecureSkipVerify:true` (сертификат self-signed). nginx:
`location = /api/agents/heartbeat { auth_basic off; }`.

### Constraint 7: Веб-панель — basic-auth + no-store
`index()` отдаёт `Cache-Control: no-store`. Браузер после popup basic-auth САМ
добавляет Authorization к same-origin fetch. Пользователь делает Ctrl+Shift+R
(hard reload), чтобы сбросить старую страницу. `loadStatus()` в try/catch
показывает `● Error:` вместо вечного "Checking...".

### Constraint 8: SSH — только пароль, НЕ ключи
Go-агент: `ssh.ServerConfig` с `PasswordCallback`. Пароль генерится
`secrets.token_urlsafe(16)` (записывается в `/opt/awg-web/agents/ssh_{name}.json`).

### Constraint 9: I1 — специальная строка AmneziaWG
I1 по умолчанию (DEFAULT_I1, предзаполнена в вопросах):
`<b 0x084481800001000300000000077469636b65747306776964676574096b696e6f706f69736b0272750000010001c00c0005000100000039001806776964676574077469636b6574730679616e646578c025c0390005000100000039002b1765787465726e616c2d7469636b6574732d776964676574066166697368610679616e646578036e657400c05d000100010000001c000457fafe25>`
(как в amneziawg_v2.0-install-SRC). I1 НЕ должен быть пустым (иначе туннель не
поднимется у клиента). Применяется ТОЛЬКО через `awg-quick up` (см. Constraint 2).

### Constraint 9b: Вопросы при установке идентичны amneziawg_v2.0-install-SRC
Скрипт `awg-manager.sh` задаёт те же вопросы, что ваш оригинальный скрипт:
Public IP (авто), Public interface, Interface name (awg0), Server IPv4/IPv6, Port,
DNS1/DNS2, AllowedIPs, Keepalive (default 15), Jc/Jmin/Jmax, S1-S4,
I1 (предзаполнен default hex), I2-I5 (пустые → Enter),
**H1-H4 (СПРАШИВАЮТСЯ, предзаполнены СЛУЧАЙНЫМИ диапазонами, как в amneziawg_v2.0-install-SRC)**.
Случайные диапазоны генерируются перед вопросом (shuf / $RANDOM, сегменты
H1∈[5, 1e8], H2∈[1e8+1, 2e8], H3∈[2e8+1, 3e8], H4∈[3e8+1, 4e8] не пересекаются).
Ответы маппятся во внутренние переменные и применяются (H1-H4 через `awg set`,
I1 через `awg-quick up`).

### Constraint 10: Пайпы команд — только PowerShell -EncodedCommand
Никогда `cmd /c "echo x | ..."` через SSH (Go ломает пайп кавычками). Только
`powershell -NoProfile -EncodedCommand <base64 utf-16le>`.

### Constraint 11: Сборка kernel-модуля AmneziaWG только из исходников
`make dkms-install` собирает модуль 1.0.0 на ядре 6.8.0-134 (проверено — работает).
НИКАКИХ PPA-fallback — только исходники с github.
ВАЖНО:
- Модуль регистрирует тип `amneziawg` (НЕ `awg`). Создавать:
  `ip link add dev awg0 type amneziawg` (тип `awg` → "No such device").
  `ip link help` НЕ показывает ни `awg`, ни `amneziawg` — не гейтить на нём.
- В `awg0.conf` НЕЛЬЗЯ оставлять пустые `I2=`,`I3=` и т.д. — модуль v1.0.0
  отвергает (`Line unrecognized: I2=`). Писать I2-I5 только если заданы
  (`${VAR:+I2 = $VAR}`).

### Constraint 12: DNS — публичные резолверы (иначе агент не соберётся)
systemd-resolved stub (127.0.0.53) на этом сервере/хостере МОЖЕТ не резолвить
github.com ("All attempts to contact name servers or networks failed") →
`go mod download` виснет бесконечно → агент не собирается (status "building"
висит вечно). ИСПРАВЛЕНИЕ (в скрипте): перезаписать `/etc/resolv.conf` на
прямые публичные резолверы:
```
rm -f /etc/resolv.conf
printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
```
Это переживёт reboot (отключает systemd-resolved stub).

### Constraint 13: WEB_PASS сохраняется в params
Скрипт пишет `WEB_PASS='...'` в `/etc/amnezia/amneziawg/params` (рядом с WEB_USER).
htpasswd записывается строкой `htpasswd -bc /etc/nginx/.htpasswd "$WEB_USER" "$WEB_PASS"`.
При ручном сбросе пароля: `htpasswd -bc /etc/nginx/.htpasswd admin "NEWPASS"` +
`nginx -s reload`.

---

## 🏗 АРХИТЕКТУРА (рабочая, порт 443)

```
                    Ubuntu 24.04  (SERVER_IP)
  Internet ──UDP──► [ awg0 :443 ]  (AmneziaWG kernel module, type amneziawg)
                       │
                       │ TUN 10.99.99.0/24
                       │
  [nginx :8585 SSL + basic-auth] ──► [FastAPI main.py :8586] ──► awg_manager.py
       │ heartbeat:8585 (auth off)                                  │
       └──────────────────────────────────────────────────────────┘
                        │
              Windows Agent (.exe) — wintun + UAPI + SSH :22
              IP 10.99.99.X, Heartbeat 30s, SSH password-only
```

Компоненты:
- **awg0** : ListenPort=443, Interface UP через `awg-quick@awg0` (systemd enabled)
- **FastAPI** :8586 (main.py + awg_manager.py), проксируется nginx :8585
- **build_agent.py** : собирает Go .exe (amneziawg-go v0.2.19, GOOS=windows)
- **index.html** : веб-панель (no-store, shareAgent кнопка, try/catch loadStatus)

---

## 📋 ФАЙЛЫ (awg-manag/)

```
awg-manag/
├── awg-manager.sh          # ГЛАВНЫЙ скрипт установки (~5200 строк, весь функционал)
├── AWG_PROMPT.md           # этот файл
├── AWG_SKILL.md            # краткий skill
├── README.md               # описание проекта
└── reference/              # рабочие файлы, ВСТРОЕННЫЕ в awg-manager.sh
    ├── main.py             # FastAPI: status, clients, agents, TOKEN-ССЫЛКИ, no-store
    ├── awg_manager.py      # AWGManager: CRUD клиентов
    ├── build_agent.py      # сборщик .exe (heartbeat :8585 https, v0.2.19)
    ├── index.html          # веб-панель (clean, shareAgent, try/catch)
    ├── agent_src/go.mod    # require amneziawg-go v0.2.19
    ├── agent_src/main.go   # Go-агент (template, placeholder-замена)
    ├── agent_src/go.sum
    ├── awg0.conf           # [Interface] с H/S/I1 (ПРИМЕР, перегенерируется)
    ├── params              # SERVER_PUB_IP, SERVER_PORT, Jc..I1, H1-H4, WEB_USER/PASS
    ├── nginx-awg-web.conf  # basic-auth + heartbeat off
    ├── awg-quick           # бинарь для fresh server
    ├── awg0.service        # systemd unit (опционально)
    └── awg-web.service     # systemd unit (опционально)
```

**Важно:** `awg-manager.sh` содержит ВСЕ файлы из `reference/` внутри себя (heredoc-блоки).
При запуске `install_web_panel_files()` записывает их в `/opt/awg-web/`. Папка `reference/`
— это зеркало для удобства редактирования; менять надо ВНУТРИ `awg-manager.sh`.

---

## 🔐 БЕЗОПАСНЫЕ ССЫЛКИ НА СКАЧИВАНИЕ АГЕНТА (требование пользователя)

Пользователь: "ссылка небезопасная, делай ссылки с токеном на 3 минуты, потом удалялись".
Реализовано в main.py:
- `POST /api/clients/{name}/agent/share` → создаёт токен (180с), копирует `.exe`
  в `/tmp/agent_dl_{token}.exe`, возвращает `{"url":"https://IP:8585/api/agentlink/{token}",
  "expires_in":180,"one_time":true}`
- `GET /api/agentlink/{token}` → one-time: отдаёт файл, сразу удаляет токен из `agent_links`,
  удаляет temp-файл через 2с. Неизвестный/просроченный → 404.
- ОРИГИНАЛ `.exe` НЕ удаляется (только временная копия).
- Кнопка 🔗 в веб-панели вызывает `shareAgent(name)` → показывает ссылку + копирует в буфер.

---

## 🚀 УСТАНОВКА НА НОВОМ СЕРВЕРЕ

```bash
# на новом сервере (Ubuntu 24.04, root):
scp awg-manager.sh root@NEW_SERVER:/root/
ssh root@NEW_SERVER
bash awg-manager.sh
# скрипт задаёт те же вопросы что amneziawg_v2.0-install-SRC:
# Public IP (авто), interface, awg0, Server IPv4/IPv6, Port, DNS1/2, AllowedIPs,
# Keepalive (15), Jc/Jmin/Jmax, S1-S4, I1 (предзаполнен), I2-I5 (Enter=пусто),
# H1-H4 (предзаполнены СЛУЧАЙНЫМИ диапазонами).
# по итогу: awg0 UP (I1 применён через awg-quick up), веб-панель на https://IP:8585,
# агенты собираются (DNS настроен на публичные резолверы).
```

Скрипт делает:
1. Устанавливает пакеты (apt, dkms, nginx, python3-venv, apache2-utils)
2. Go 1.24.4
3. AmneziaWG (сборка из исходников на 6.8.0-134, модуль 1.0.0)
4. Создаёт awg0 (`ip link add type amneziawg`), `awg set` для jc/jmin/jmax/s1-s4/h1-h4
5. Пишет awg0.conf (I1=<b 0x...>, H1-H4, Jc/S; пустые I2-I5 НЕ пишутся)
6. `awg-quick down; awg-quick up` (применяет I1 через setconf), enable `awg-quick@awg0`
7. Пишет веб-панель (main.py, awg_manager.py, build_agent.py, index.html)
8. Python venv + FastAPI, systemd awg-web
9. nginx :8585 SSL + basic-auth + heartbeat-off, htpasswd ($WEB_USER/$WEB_PASS)
10. Настраивает DNS (публичные резолверы) — агенты соберутся
11. Включает сервисы

---

## ✅ ПРОВЕРКА ПОСЛЕ УСТАНОВКИ

1. `awg show awg0` → видны Jc/Jmin/Jmax/S1-S4/**H1-H4**/**I1** + пиры,
   `latest handshake` через ~30с после запуска агента
2. `ip -br link show awg0` → UP
3. Браузер: `https://IP:8585/` → логин admin/pass → **Ctrl+Shift+R** → `● Online - IP:443`
4. Создать клиента в панели → Build agent → (ждать ~60с, статус building→success)
   → скачать .exe по токен-ссылке → запустить на Windows
5. `awg show awg0` → пир клиента, handshake < 1 мин, transfer растёт
6. `bash -c "echo > /dev/tcp/10.99.99.X/22"` → порт 22 агента OPEN (SSH сервер жив)
7. `grep heartbeat /var/log/nginx/access.log | tail` → `POST .../api/agents/heartbeat ... 200`

---

## 🖥 КОНСОЛЬНОЕ МЕНЮ (awg-manager.sh → manageMenu)

После установки `bash /root/awg-manager.sh` открывает меню (14 пунктов).
Все пункты РАБОТАЮТ (исправлены баги: `newClient: command not found`, неверный
статус AWG, пустой список при удалении).

### Статус AWG в меню
Показывается через `ip -br link show awg0 | grep UP` (НЕ `systemctl is-active awg0` —
awg0 это интерфейс, а не юнит; `awg-quick@awg0` — юнит). Если interface UP → "active".

### Клиенты через веб-API (НЕ через awg0.conf grep)
Клиенты управляются FastAPI. Меню дёргает API через curl (basic-auth):
- `printClients()` — заполняет массив `CLIENT_NAMES` из `GET /api/status`,
  выводит пронумерованный список `1) имя`, `2) имя`...
- `selectClient()` — `read` номера → `CLIENT_SEL` = выбранное имя
- `api_ask_creds()` — берёт пароль из `$AMNEZIAWG_DIR/params` (WEB_PASS) или
  спрашивает один раз (сохраняет в `WEB_PASS_CACHE` на сессию меню)
- `api_get/post/del()` — curl-обёртки с `-u "$WEB_USER_CACHE:$WEB_PASS_CACHE" -k`

### Пункты меню (с выбором по номеру)
```
1) Add a new user        → newClient        (ввод имени)
2) List all users        → listClients      (printClients: 1) .. N) )
3) Revoke existing user   → revokeClient     (printClients + selectClient по номеру)
4) Show client QR        → showClientQR     (printClients + selectClient, qrencode -t ANSIUTF8)
5) Change I1-I5 params    → changeIParams    (показ I1-I5, sed в awg0.conf, awg-quick down;up)
6) --- Web Panel ---      → manage_web_panel (status + restart)
7) Build agent (.exe)     → manage_build_agent (printClients + selectClient по номеру)
8) Change web password    → change_web_password (htpasswd + reload + params WEB_PASS)
9) Change web port        → change_web_port
10) Certificate           → manage_certificate (Let's Encrypt / self-signed)
11) Restart services      → manage_restart (AWG/Panel/nginx/All)
12) View logs             → manage_logs (panel/nginx)
13) Backup / Restore      → manage_backup
14) Uninstall             → manage_uninstall
0) Exit
```

### КРИТИЧНО для меню
- При `source awg-manager.sh` меню НЕ запускается (guard `BASH_SOURCE[0]==0` в конце).
  Запуск только при `bash awg-manager.sh`. Это чтобы функции можно было тестировать отдельно.
- НЕ дублируй python-парсер статуса в каждой функции — используй `printClients()`.
- `revokeClient`/`showClientQR`/`manage_build_agent` НЕ спрашивают имя вручную —
  вызывают `printClients` + `selectClient` (выбор цифрой).
- Пароль панели: если `WEB_PASS` нет в params, `api_ask_creds` спросит ОДИН раз
  за сессию меню (не при каждом пункте).

---

## ⚠️ PITFALLS (не повторять)

- НЕ менять ListenPort без спроса (пользователь чувствителен к смене портов).
- НЕ вызывать `awg set awg0 i1 <hex>` — модуль отвергает ("Invalid argument").
  I1 только через `awg-quick up` (setconf принимает I1=<b 0x...>).
- Перед `awg-quick up` делать `awg-quick down` (иначе "already exists" → I1 не применится).
- НЕ оставлять basic-auth на `/api/agents/heartbeat` (EOF).
- ВСЕГДА `no-store` в `index()` (браузер закэширует "Checking..." навсегда).
- I1 НЕ должен быть пустым в конфиге (туннель не поднимется) — скрипт подставляет DEFAULT_I1.
- `make dkms-install` собирает модуль из исходников на 6.8.0-134. Работает (проверено).
  `ip link help` НЕ показывает `awg`/`amneziawg`, но `ip link add dev awg0 type amneziawg`
  работает — не проверять `ip link help`.
- DNS: systemd-resolved stub МОЖЕТ не резолвить github → агент не соберётся.
  Скрипт ставит публичные резолверы (1.1.1.1/8.8.8.8) — не убирать.
- НЕ сохранять реальные пароли/ключи в чат или память.
- После reboot: `awg-quick@awg0` + `awg-web` + `nginx` все enabled → auto-recover.
- H1-H4 СПРАШИВАЮТСЯ при установке (случайные диапазоны), не генерятся молча.
