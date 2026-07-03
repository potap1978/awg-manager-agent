# PROMPT: AmneziaWG Full Stack Project (Ubuntu 24.04 + Windows Agent)

## ⚠️ ЖЁСТКИЕ НЕПРИКАСАЕМЫЕ CONSTRAINTS

Эти правила **ЗАПРЕЩЕНО** нарушать. Они выстраданы часами отладки.

### Constraint 1: ТОЛЬКО AmneziaWG, НИКАКОГО WireGuard

- Никогда не используй `wg`, `wg-quick`, `wireguard` — ни в командах, ни в коде, ни в конфигах.
- Везде: `awg`, `amneziawg`, `AmneziaWG`.
- Даже если кажется, что WireGuard «похож» — он не поддерживает Jc/Jmin/Jmax/S1-S4/H1-H4/I1-I5.
- Конфигурация ядра: `awg set awg0 ...`, а НЕ `wg set`.
- Статус: `awg show`, `awg show awg0`, `awg show all dump`.
- Интерфейс: `awg0`, не `wg0`.

### Constraint 2: AllowedIPs — только подсеть туннеля

```ini
; ПРАВИЛЬНО (всегда)
AllowedIPs = 10.99.99.0/24, fd42:42:42::/64

; ЗАПРЕЩЕНО
AllowedIPs = 0.0.0.0/0, ::/0
```

**Причина**: Агент не должен маршрутизировать весь трафик через VPN, только трафик к другим пирам в подсети. Это VPN для администрирования, а не для прокси всего трафика.

### Constraint 3: Address клиента = /24, НЕ /32

```ini
; ПРАВИЛЬНО (в Address клиентского конфига)
Address = 10.99.99.2/24, fd42:42:42::2/64

; ЗАПРЕЩЕНО (НЕ РАБОТАЕТ на Windows)
Address = 10.99.99.2/32, fd42:42:42::2/128
```

**Причина**: Windows не создаёт connected route для /32 адреса. Без connected route агент не может общаться с сервером через туннель. `/24` заставляет Windows создать маршрут в подсеть.

**Важно**: В `AllowedIPs` в `awg0.conf` сервера — `/32` и `/128`:
```ini
; /etc/amnezia/amneziawg/awg0.conf — тут /32
AllowedIPs = 10.99.99.2/32, fd42:42:42::2/128
```

В клиентском `.conf` — `/24` и `/64`:
```ini
; client.conf — тут /24
Address = 10.99.99.2/24, fd42:42:42::2/64
```

### Constraint 4: amneziawg-go строго v0.2.19

```go
// go.mod — ТОЛЬКО v0.2.19
require github.com/amnezia-vpn/amneziawg-go v0.2.19
```

**Причина**: В v0.2.20+ сломали поддержку AWG 2.0 параметров S3, S4, I1-I5. При попытке использовать новую версию UAPI не принимает эти параметры, соединение не поднимается.

**build_agent.py** принудительно перезаписывает `go.mod` с v0.2.19 независимо от того, что в template.

### Constraint 5: SSH — только пароль, НЕ ключи

```go
// ПРАВИЛЬНО
config := &ssh.ServerConfig{
    PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
        if c.User() == username && string(pass) == password {
            return nil, nil
        }
        return nil, fmt.Errorf("auth failed")
    },
}

// НЕ ИСПОЛЬЗОВАТЬ
// PublicKeyCallback — только парольная аутентификация
```

**Причина**: Агент деплоится через веб-панель (скачивание .exe), и пароль передаётся через API. Ключи неудобно встраивать в бинарник.

### Constraint 6: S3, S4, I1-I5 обязательны в UAPI

При конфигурации через UAPI в агенте — передаются **ВСЕ** параметры:
```go
config := fmt.Sprintf(`set=0
private_key=%s
listen_port=%d
jc=%s
jmin=%s
jmax=%s
s1=%s
s2=%s
s3=%s  // обязательно
s4=%s  // обязательно
h1=%s
h2=%s
h3=%s
h4=%s
i1=%s  // обязательно
i2=%s
i3=%s
i4=%s
i5=%s
`, ...)
```

### Constraint 7: Пайпы — только PowerShell -EncodedCommand

**Никогда** не передавай команды с `|` через `ssh.exec_command()` напрямую.

```python
# ЗАПРЕЩЕНО
ssh.exec_command("echo test | Out-Printer 'Printer Name'")
# ↑ Go exec.Command обернёт аргумент в \" → cmd.exe сломает пайп

# ПРАВИЛЬНО
ps_script = "echo test | Out-Printer 'Printer Name'"
encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
ssh.exec_command(f"powershell -NoProfile -EncodedCommand {encoded}")
```

---

## 🏗 ПОЛНАЯ АРХИТЕКТУРА

### Схема

```
                         ┌─────────────────────────────────────┐
                         │         Ubuntu Server 24.04         │
                         │           198.51.100.1            │
                         │                                     │
  ┌──────────┐           │  ┌─────────┐    ┌───────────────┐   │
  │ Internet │◄──────────┤  │  nginx  │───►│  FastAPI:8586  │   │
  └──────────┘   :443    │  │  :443   │    │  (main.py)     │   │
                  :80    │  │  :80    │    │  + awg_manager │   │
                  :8585  │  │  :8585  │    │               │   │
                         │  └────┬────┘    └───────┬───────┘   │
                         │       │                 │           │
                         │       │          ┌──────▼───────┐  │
                         │       │          │  awg (ядро)  │  │
                         │       │          │  awg0 :53602 │  │
                         │       │          └──────┬───────┘  │
                         │       │                 │           │
                         └───────┼─────────────────┼───────────┘
                                 │                 │
                           AWG tunnel      AWG tunnel
                         10.99.99.0/24    fd42:42:42::/64
                                 │                 │
                         ┌───────┼─────────────────┼───────────┐
                         │       │                 │           │
                         │  ┌────▼─────────────────▼───────┐  │
                         │  │      Windows Agent (.exe)     │  │
                         │  │      wintun + UAPI + SSH     │  │
                         │  │      IP: 10.99.99.2          │  │
                         │  │      SSH порт: 22            │  │
                         │  │      Heartbeat: 30 сек       │  │
                         │  └──────────────────────────────┘  │
                         │         Windows PC                 │
                         └────────────────────────────────────┘
```

### Компоненты

#### 1. AWG Kernel Module (ядро Ubuntu)

Установлен через `.deb` пакет. Создаёт виртуальный сетевой интерфейс `awg0`.

**Команды работы с AWG:**
```bash
# Создание интерфейса
ip link add dev awg0 type awg

# Конфигурация
awg set awg0 private-key /etc/amnezia/amneziawg/privatekey
awg set awg0 listen-port 53602
awg set awg0 jc 10
awg set awg0 jmin 50
awg set awg0 jmax 1000
awg set awg0 s1 26
awg set awg0 s2 45
awg set awg0 s3 129
awg set awg0 s4 21
awg set awg0 h1 "189274651-189274651"     # H1-H4: формат "N-N" или "N"
awg set awg0 h2 "189274651-189274651"
awg set awg0 h3 "189274651-189274651"
awg set awg0 h4 "189274651-189274651"
awg set awg0 i1 "<b ...>"                 # hex-строка
awg set awg0 i2 "<i ...>"                 # hex-строка
awg set awg0 i3 "<i ...>"
awg set awg0 i4 "<i ...>"
awg set awg0 i5 "<i ...>"

# Добавление пира
awg set awg0 peer <pubkey> preshared-key <tmpfile> allowed-ips 10.99.99.2/32,fd42:42:42::2/128

# Удаление пира
awg set awg0 peer <pubkey> remove

# Статус
awg show awg0
awg show all dump

# Up
ip link set awg0 up
ip addr add 10.99.99.1/24 dev awg0
ip addr add fd42:42:42::1/64 dev awg0
```

#### 2. FastAPI веб-панель (Python)

**main.py** — точки входа:
- `@app.on_event("startup")` — проверка awg, загрузка params из /etc/amnezia/amneziawg/params, запуск cleanup thread
- `@app.get("/")` — HTML веб-интерфейс (index.html)
- `@app.get("/api/status")` — статус сервера + список клиентов
- `@app.post("/api/clients")` — создание клиента (делегирует awg_manager.add_client())
- `@app.delete("/api/clients/{name}")` — удаление клиента (awg_manager.revoke_client())
- `@app.get("/api/clients/{name}/config")` — текст конфига
- `@app.get("/api/clients/{name}/config/download")` — скачивание .conf
- `@app.get("/api/clients/{name}/config/qr")` — QR-код PNG
- `@app.post("/api/clients/{name}/agent/build")` — сборка .exe
- `@app.get("/api/clients/{name}/agent/download")` — скачать .exe
- `@app.get("/api/clients/{name}/agent/ssh")` — SSH credentials
- `@app.get("/api/agents")` — список агентов
- `@app.delete("/api/agents/{name}")` — удаление агента
- `@app.post("/api/agents/heartbeat")` — heartbeat от агента (без auth)
- `@app.post("/api/share")` — создание временной ссылки
- `@app.get("/api/share/{token}")` — скачивание по ссылке

**awg_manager.py** — класс AWGManager:
```python
class AWGManager:
    def __init__(self, nic="awg0"):
        self.nic = nic
        self.server_ip = self._get_server_ip()
        self.server_pub = self._get_server_pub()
        self.params = self._load_params()

    def add_client(self, name):        # → dict с данными клиента
    def revoke_client(self, name):     # → {"status":"ok"}
    def get_clients(self):             # → список клиентов
    def get_server_status(self):       # → статус интерфейса
    def _next_ip(self):                # выбор следующего свободного IP
    def _gen_keys(self):               # генерация ключей через awg genkey
    def _load_params(self):            # чтение /etc/amnezia/amneziawg/params
    def _register_peer(self, pub, ps, ips):   # awg set peer
    def _unregister_peer(self, pub):          # awg set peer remove
```

#### 3. Go-агент (.exe для Windows)

**main.go** структура:
```go
package main

import (
    "github.com/amnezia-vpn/amneziawg-go/conn"
    "github.com/amnezia-vpn/amneziawg-go/device"
    "github.com/amnezia-vpn/amneziawg-go/tun"
    "golang.org/x/crypto/ssh"
    // ...
)

// Плейсхолдеры (заменяются build_agent.py):
var clientName = "CLIENT_NAME_PLACEHOLDER"
var serverIP = "SERVER_PUB_IP_PLACEHOLDER"
var serverPort = SERVER_PORT_PLACEHOLDER
var privateKey = "PRIVATE_KEY_PLACEHOLDER"
var presharedKey = "PRESHARED_KEY_PLACEHOLDER"
var address = "ADDRESS_PLACEHOLDER"
var addressV6 = "ADDRESS_V6_PLACEHOLDER"
var dns = "DNS_PLACEHOLDER"
var sshUsername = "SSH_USERNAME_PLACEHOLDER"
var sshPassword = "SSH_PASSWORD_PLACEHOLDER"
var serverPubKey = "SERVER_PUB_KEY_PLACEHOLDER"

// AWG 2.0 параметры (hex):
var jc = "JC_PLACEHOLDER"
var jmin = "JMIN_PLACEHOLDER"
// ... и т.д. до h1-h4, i1-i5

// WINTUN_DLL_BASE64_PLACEHOLDER — встраивается в бинарник

func main() {
    // 1. Создание TUN устройства
    tunDevice, err := amneziawg.NewTunDevice("awg0", 1420)

    // 2. UAPI конфигурация
    uapiSetConfig(...)

    // 3. Установка IP и маски
    setupIP()

    // 4. Маршруты
    setupRoutes()

    // 5. SSH сервер (горутина)
    go startSSH()

    // 6. Heartbeat (горутина)
    go startHeartbeat()

    // 7. Блокировка (ждём сигнала)
    select {}
}
```

#### 4. Nginx reverse proxy

Три server блока:
- **Порт 80**: heartbeat endpoint + ACME challenge + редирект на 443
- **Порт 443**: HTTPS + Basic Auth, прокси на FastAPI:8586, исключение `/api/share/` из auth
- **Порт 8585**: HTTPS + Basic Auth, прокси на 127.0.0.1:8586

---

## 📋 ПОЛНЫЕ АЛГОРИТМЫ

### add_client() — пошагово

```python
def add_client(self, name: str) -> dict:
    """
    1. Валидация имени (только латиница, цифры, подчёркивание)
    2. Генерация ключей
    3. Выбор IP
    4. Чтение awg0.conf
    5. Добавление блока [Peer] в awg0.conf
    6. Запись awg0.conf
    7. Регистрация в ядре через awg set + tmpfile
    8. Генерация клиентского .conf
    9. Генерация SSH пароля
    10. Сохранение SSH credentials
    11. Возврат результата
    """

def _gen_keys(self):
    """Генерирует ключи через awg genkey и awg pubkey"""
    priv = subprocess.check_output(["awg", "genkey"]).decode().strip()
    pub = subprocess.check_output(
        ["awg", "pubkey"], input=priv.encode()
    ).decode().strip()
    return priv, pub

def _gen_psk(self):
    """Генерирует preshared key"""
    return subprocess.check_output(["awg", "genpsk"]).decode().strip()

def _next_ip(self) -> int:
    """Определяет следующий свободный IP в подсети 10.99.99.0/24"""
    # Ищем занятые IP через awg show dump
    try:
        dump = subprocess.check_output(
            ["awg", "show", self.nic, "dump"]
        ).decode()
        # Формат dump: interface, private, port, ...
        #            peer, preshared, endpoint, allowedips, ...
        used = set()
        for line in dump.splitlines():
            parts = line.strip().split()
            if len(parts) >= 5 and parts[4]:  # allowedips
                for ip in parts[4].split(","):
                    ip = ip.strip().split("/")[0]
                    if ip.startswith("10.66.66."):
                        used.add(int(ip.split(".")[3]))
    except:
        used = set()
    used.add(1)  # сервер
    used.add(0)  # broadcast

    for i in range(2, 255):
        if i not in used:
            return i
    raise Exception("No free IPs in subnet")

def _register_peer(self, pub, ps, ipv4, ipv6):
    """Регистрирует peer в ядре через временный файл"""
    # ВАЖНО: используем NamedTemporaryFile, а НЕ process substitution
    with tempfile.NamedTemporaryFile(mode='w', delete=False) as f:
        f.write(ps)
        tmpfile = f.name
    try:
        subprocess.run([
            "awg", "set", self.nic,
            "peer", pub,
            "preshared-key", tmpfile,
            "allowed-ips", f"{ipv4}/32,{ipv6}/128",
        ], check=True)
    finally:
        os.unlink(tmpfile)

def _unregister_peer(self, pub):
    """Удаляет peer из ядра"""
    subprocess.run([
        "awg", "set", self.nic,
        "peer", pub, "remove",
    ], check=True)
```

### revoke_client() — пошагово

```python
def revoke_client(self, name: str) -> dict:
    """
    1. Ищем блок [Peer] с # Name = {name} в awg0.conf
    2. Если не нашли — возвращаем ошибку
    3. Извлекаем PublicKey из найденного блока
    4. awg set ... peer ... remove
    5. Удаляем блок из конфига
    6. Сохраняем обновлённый конфиг
    7. Удаляем /opt/awg-web/clients/{name}.conf
    8. Удаляем /opt/awg-web/agents/{name}.exe (если есть)
    9. Удаляем /opt/awg-web/agents/ssh_{name}.json (если есть)
    10. Возвращаем {"status": "ok", "peer_removed": pubkey}
    """
```

**Формат awg0.conf (парсинг INI-секций):**

```ini
[Interface]
PrivateKey = ...
Address = 10.99.99.1/24
ListenPort = 53602
Jc = 10
Jmin = 50
Jmax = 1000
S1 = 26
S2 = 45
S3 = 129
S4 = 21
H1 = 189274651-189274651
H2 = 189274651-189274651
H3 = 189274651-189274651
H4 = 189274651-189274651
I1 = <b ...
I2 = <i ...
I3 = <i ...
I4 = <i ...
I5 = <i ...

# Name = client01
[Peer]
PublicKey = ...
PresharedKey = ...
AllowedIPs = 10.99.99.2/32, fd42:42:42::2/128
```

Каждый блок `[Peer]` отделён от других пустой строкой. Комментарий `# Name = ...` предшествует `[Peer]`.

**Парсинг:**
```python
def _parse_conf_blocks(self):
    content = open(f"/etc/amnezia/amneziawg/{self.nic}.conf").read()
    blocks = content.strip().split("\n\n")
    # first block — [Interface]
    peers = blocks[1:]  # остальные — [Peer]
    return peers

def _rebuild_conf(self, interface_block, peer_blocks):
    return interface_block.strip() + "\n\n" + "\n\n".join(peer_blocks)
```

### build_agent() — пошагово

```python
def build_agent(name, extra_env=None):
    """
    1. Копируем agent_tmpl → agent_src/{name}
    2. Читаем /opt/awg-web/clients/{name}.conf
    3. Парсим конфиг (секции [Interface] и [Peer])
    4. Извлекаем: private_key, address, dns, jc, jmin, ..., server_pub, preshared
    5. Генерируем SSH пароль (16 байт token_urlsafe)
    6. Заменяем плейсхолдеры в main.go
    7. Встраиваем wintun.dll (base64)
    8. Перезаписываем go.mod с amneziawg-go v0.2.19
    9. go mod tidy + go mod download
    10. GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags="-s -w"
    11. Сохраняем .exe в /opt/awg-web/agents/{name}.exe
    12. Сохраняем SSH credentials в /opt/awg-web/agents/ssh_{name}.json
    13. Очищаем agent_src/{name}
    14. Возвращаем путь к .exe
    """
```

**Плейсхолдеры в main.go:**

```go
var clientName = "CLIENT_NAME_PLACEHOLDER"
var serverIP = "SERVER_PUB_IP_PLACEHOLDER"
var serverPort = SERVER_PORT_PLACEHOLDER
var privateKey = "PRIVATE_KEY_PLACEHOLDER"
var presharedKey = "PRESHARED_KEY_PLACEHOLDER"
var address = "ADDRESS_PLACEHOLDER"
var addressV6 = "ADDRESS_V6_PLACEHOLDER"
var dns = "DNS_PLACEHOLDER"
var sshUsername = "SSH_USERNAME_PLACEHOLDER"
var sshPassword = "SSH_PASSWORD_PLACEHOLDER"
var serverPubKey = "SERVER_PUB_KEY_PLACEHOLDER"

// AWG 2.0 (hex)
var jc = "JC_PLACEHOLDER"
var jmin = "JMIN_PLACEHOLDER"
var jmax = "JMAX_PLACEHOLDER"
var s1 = "S1_PLACEHOLDER"
var s2 = "S2_PLACEHOLDER"
var s3 = "S3_PLACEHOLDER"
var s4 = "S4_PLACEHOLDER"
var h1 = "H1_PLACEHOLDER"
var h2 = "H2_PLACEHOLDER"
var h3 = "H3_PLACEHOLDER"
var h4 = "H4_PLACEHOLDER"
var i1 = "I1_PLACEHOLDER"
var i2 = "I2_PLACEHOLDER"
var i3 = "I3_PLACEHOLDER"
var i4 = "I4_PLACEHOLDER"
var i5 = "I5_PLACEHOLDER"
```

**go.mod (принудительно):**

```go
module agent

go 1.23

require (
    github.com/amnezia-vpn/amneziawg-go v0.2.19
    golang.org/x/crypto v0.28.0
    golang.org/x/sys v0.26.0
)

require (
    github.com/google/btree v1.1.3 // indirect
    golang.org/x/net v0.30.0 // indirect
)
```

---

## 🔌 UAPI В АГЕНТЕ (ДЕТАЛИ)

### Подключение

```go
import (
    "github.com/amnezia-vpn/amneziawg-go/uapi"
)

func uapiConnect() (*uapi.Conn, error) {
    // Named pipe Windows
    pipePath := `\\.\pipe\ProtectedPrefix\Nsi\AmneziaWG\awg0`
    conn, err := uapi.Dial(pipePath)
    if err != nil {
        return nil, err
    }
    return conn, nil
}
```

### Установка конфига

```go
func uapiSetConfig(conn *uapi.Conn, cfg clientConfig) error {
    // Interface config
    setCmd := fmt.Sprintf(`set=0
private_key=%s
listen_port=%d
jc=%s
jmin=%s
jmax=%s
s1=%s
s2=%s
s3=%s
s4=%s
h1=%s
h2=%s
h3=%s
h4=%s
i1=%s
i2=%s
i3=%s
i4=%s
i5=%s
`,
        b64ToHex(cfg.PrivateKey),
        cfg.ListenPort,
        b64ToHex(cfg.Jc), b64ToHex(cfg.Jmin), b64ToHex(cfg.Jmax),
        b64ToHex(cfg.S1), b64ToHex(cfg.S2),
        b64ToHex(cfg.S3), b64ToHex(cfg.S4),
        b64ToHex(cfg.H1), b64ToHex(cfg.H2),
        b64ToHex(cfg.H3), b64ToHex(cfg.H4),
        b64ToHex(cfg.I1), b64ToHex(cfg.I2),
        b64ToHex(cfg.I3), b64ToHex(cfg.I4), b64ToHex(cfg.I5),
    )
    _, err := conn.Write([]byte(setCmd))
    if err != nil {
        return fmt.Errorf("write config: %w", err)
    }

    // Peer config
    peerCmd := fmt.Sprintf(`set=0
public_key=%s
preshared_key=%s
allowed_ip=%s
endpoint=%s:%d
persistent_keepalive_interval=25
`,
        b64ToHex(cfg.ServerPubKey),
        b64ToHex(cfg.PresharedKey),
        cfg.AllowedIPs,
        cfg.ServerIP, cfg.ServerPort,
    )
    _, err = conn.Write([]byte(peerCmd))
    if err != nil {
        return fmt.Errorf("write peer: %w", err)
    }

    return nil
}
```

### b64ToHex

```go
func b64ToHex(s string) string {
    decoded, err := base64.StdEncoding.DecodeString(s)
    if err != nil {
        return s // fallback: вернуть как есть
    }
    return hex.EncodeToString(decoded)
}
```

**Зачем hex?** UAPI в AmneziaWG ожидает hex-формат для бинарных полей (ключи, junk параметры, init пакеты). WireGuard использует base64, но AmneziaWG изменил протокол UAPI.

---

## 🔑 SSH-СЕРВЕР В АГЕНТЕ (ДЕТАЛИ)

### Полный код

```go
func startSSH() {
    config := &ssh.ServerConfig{
        PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
            if c.User() == sshUsername && string(pass) == sshPassword {
                return nil, nil
            }
            return nil, fmt.Errorf("password rejected for %s", c.User())
        },
        // Не используем PublicKeyCallback
        ServerVersion: "SSH-2.0-OpenSSH_for_Windows_8.1",
    }

    privateBytes := generateSSHHostKey() // генерируем или используем фиксированный key
    private, err := ssh.ParsePrivateKey(privateBytes)
    if err != nil {
        log.Fatalf("Failed to parse private key: %v", err)
    }
    config.AddHostKey(private)

    // Bind retry: 20 попыток по 500мс
    var listener net.Listener
    for i := 0; i < 20; i++ {
        listener, err = net.Listen("tcp", ":22")
        if err == nil {
            break
        }
        log.Printf("SSH bind attempt %d failed: %v", i+1, err)
        time.Sleep(500 * time.Millisecond)
    }
    if listener == nil {
        log.Fatalf("Failed to bind SSH after 20 attempts")
    }
    log.Printf("SSH server listening on :22")

    for {
        conn, err := listener.Accept()
        if err != nil {
            log.Printf("SSH accept error: %v", err)
            continue
        }
        go handleSSHConnection(conn, config)
    }
}

func handleSSHConnection(conn net.Conn, config *ssh.ServerConfig) {
    srv, chans, reqs, err := ssh.NewServerConn(conn, config)
    if err != nil {
        log.Printf("SSH handshake failed: %v", err)
        return
    }
    defer srv.Close()

    go ssh.DiscardRequests(reqs)

    for newChannel := range chans {
        if newChannel.ChannelType() != "session" {
            newChannel.Reject(ssh.UnknownChannelType, "unknown channel type")
            continue
        }

        channel, requests, err := newChannel.Accept()
        if err != nil {
            log.Printf("Could not accept channel: %v", err)
            continue
        }

        go func() {
            defer channel.Close()
            for req := range requests {
                switch req.Type {
                case "exec":
                    handleExec(channel, req)
                case "shell":
                    handleShell(channel, req)
                case "pty-req":
                    req.Reply(true, nil)
                default:
                    req.Reply(false, nil)
                }
            }
        }()
    }
}
```

### Обработка exec

```go
func handleExec(channel ssh.Channel, req *ssh.Request) {
    var payload struct {
        Command string
    }
    if err := ssh.Unmarshal(req.Payload, &payload); err != nil {
        log.Printf("Failed to unmarshal exec payload: %v", err)
        req.Reply(false, nil)
        return
    }
    req.Reply(true, nil)

    log.Printf("Executing: %s", payload.Command)

    // ВАЖНО: команда идёт через cmd.exe /C
    cmd := exec.Command("cmd.exe", "/C", payload.Command)

    var stdout, stderr bytes.Buffer
    cmd.Stdout = &stdout
    cmd.Stderr = &stderr

    err := cmd.Run()

    if err != nil {
        stderr.WriteString(err.Error())
    }

    // Отправляем код возврата
    exitStatus := 0
    if err != nil {
        if exitErr, ok := err.(*exec.ExitError); ok {
            exitStatus = exitErr.ExitCode()
        } else {
            exitStatus = 1
        }
    }

    channel.Write(stdout.Bytes())
    channel.Stderr().Write(stderr.Bytes())
    channel.SendRequest("exit-status", false,
        ssh.Marshal(struct{ ExitStatus uint32 }{uint32(exitStatus)}))
}
```

### Обработка shell (hex-формат для вывода)

```go
func handleShell(channel ssh.Channel, req *ssh.Request) {
    req.Reply(true, nil)

    // Создаём cmd.exe для интерактивной сессии
    cmd := exec.Command("cmd.exe")
    cmd.Stdin = channel
    cmd.Stdout = channel
    cmd.Stderr = channel.Stderr()

    // Устанавливаем кодировку 65001 (UTF-8) для корректного вывода
    cmd.Env = append(os.Environ(), "CHCP=65001")

    cmd.Run()
    channel.Close()
}
```

---

## 🖨 ПЕЧАТЬ (ПОЛНЫЙ РАЗБОР ПРОБЛЕМЫ)

### Почему не работает простой способ

```powershell
# ПРОБЛЕМА 1: Пайп ломается
ssh.exec_command("cmd /c echo test | Out-Printer 'Name'")
# Go transform: cmd.exe /C "cmd /c echo test | Out-Printer 'Name'"
# cmd.exe видит: "cmd /c echo test | Out-Printer 'Name'" (с кавычками)
# Кавычки ломают интерпретацию |

# ПРОБЛЕМА 2: Кодировка
ssh.exec_command("cmd /c echo Привет > file.txt")
# cmd.exe выдаёт в CP866
# Out-Printer ожидает Windows-1251
# → кракозябры
```

### Решение: PowerShell -EncodedCommand

```python
import base64

def print_via_ssh(ssh, printer_name, text):
    """
    Печать текста на принтер Windows через SSH агента.
    Использует PowerShell -EncodedCommand для обхода проблем с пайпами.
    """
    ps_script = f'''
$text = @"
{text}
"@
$file = "$env:TEMP\\print_{uuid4().hex}.txt"
[IO.File]::WriteAllText($file, $text, [Text.Encoding]::UTF8)
Get-Content $file -Encoding UTF8 | Out-Printer -Name "{printer_name}"
Remove-Item $file
'''
    # Кодируем в UTF-16LE (PowerShell ожидает именно так)
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -NonInteractive -EncodedCommand {encoded}"

    stdin, stdout, stderr = ssh.exec_command(cmd)
    out = stdout.read().decode("utf-8", errors="replace")
    err = stderr.read().decode("utf-8", errors="replace")

    if err:
        log.warning(f"Print stderr: {err}")

    return out
```

### Известные принтеры на клиенте

```python
PRINTERS = [
    "Продажи-стол 2",
    "Продажи стол 01",
    "Продажи 2 стол",
    "Продажи - 02",
    # Все — Canon Generic Plus UFR II V240
]
```

### Проверка принтеров через SSH

```powershell
# Список принтеров
Get-Printer | Select-Object Name, DriverName, PortName

# Проверка конкретного принтера
Get-Printer -Name "Продажи-стол 2" | Format-List
```

---

## 📸 СКРИНШОТ (ПОЛНЫЙ РАЗБОР)

### PowerShell на клиенте

```powershell
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Захват экрана
$bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$bitmap = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)

# Конвертация в PNG → base64
$stream = New-Object IO.MemoryStream
$bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
$bytes = $stream.ToArray()
$stream.Close()
$graphics.Dispose()
$bitmap.Dispose()

# Выводим ТОЛЬКО base64 строку (никакого мусора)
[Convert]::ToBase64String($bytes)
```

### Python на сервере

```python
import re
import base64

def take_screenshot(ssh, client_name):
    ps_script = """
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$bitmap = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)
$stream = New-Object IO.MemoryStream
$bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
[Convert]::ToBase64String($stream.ToArray())
"""

    # PowerShell -EncodedCommand
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -NonInteractive -EncodedCommand {encoded}"

    stdin, stdout, stderr = ssh.exec_command(cmd)
    output = stdout.read().decode("utf-8", errors="replace")

    # Извлекаем PNG base64
    # PNG base64 всегда начинается с iVBOR
    match = re.search(r'(iVBOR[A-Za-z0-9+/=]+)', output)
    if not match:
        err = stderr.read().decode("utf-8", errors="replace")
        raise Exception(f"Screenshot failed: {err}")

    # Декодируем и сохраняем
    png_data = base64.b64decode(match.group(1))
    save_path = f"/opt/awg-web/agents/desktop_{client_name}.png"
    with open(save_path, "wb") as f:
        f.write(png_data)

    log.info(f"Screenshot saved: {save_path} ({len(png_data)} bytes)")

    # Создаём временную ссылку
    share_resp = requests.post(
        f"http://localhost:8586/api/share?file={save_path}"
    )
    share_data = share_resp.json()

    return {
        "file": save_path,
        "size": len(png_data),
        "share_url": share_data["url"],
        "expires_in": share_data["expires_in"],
    }
```

---

## 🔗 SHARE ENDPOINT (ПОЛНЫЙ КОД)

### main.py — share

```python
import secrets
import time
import threading
import os
from fastapi import HTTPException
from fastapi.responses import FileResponse

# In-memory хранилище: {token: (filepath, expires_at)}
shared_files = {}
shared_files_lock = threading.Lock()

def start_cleanup_thread():
    """Запускает фоновый тред для очистки просроченных файлов"""
    def cleanup():
        while True:
            time.sleep(30)
            now = time.time()
            with shared_files_lock:
                expired = []
                for token, (path, exp) in shared_files.items():
                    if now > exp:
                        expired.append(token)
                for token in expired:
                    filepath, _ = shared_files.pop(token)
                    try:
                        if os.path.exists(filepath):
                            os.remove(filepath)
                            log.info(f"Cleaned up expired shared file: {filepath}")
                    except Exception as e:
                        log.error(f"Cleanup error: {e}")

    thread = threading.Thread(target=cleanup, daemon=True)
    thread.start()


@app.on_event("startup")
async def startup():
    start_cleanup_thread()


@app.post("/api/share")
async def share_file(file: str):
    """Создаёт временную ссылку на файл (4 минуты)"""
    if not os.path.exists(file):
        raise HTTPException(status_code=404, detail="File not found")

    token = secrets.token_urlsafe(24)  # 32 символа, высокоэнтропийный
    expires_at = time.time() + 240     # 4 минуты

    with shared_files_lock:
        shared_files[token] = (file, expires_at)

    return {
        "url": f"/api/share/{token}",
        "token": token,
        "expires_in": 240,
        "file": os.path.basename(file),
    }


@app.get("/api/share/{token}")
async def get_shared_file(token: str):
    """Отдаёт файл по временной ссылке"""
    with shared_files_lock:
        data = shared_files.get(token)

    if not data:
        raise HTTPException(status_code=404, detail="Link expired or invalid")

    filepath, expires_at = data

    if time.time() > expires_at:
        with shared_files_lock:
            shared_files.pop(token, None)
        try:
            if os.path.exists(filepath):
                os.remove(filepath)
        except:
            pass
        raise HTTPException(status_code=404, detail="Link expired")

    return FileResponse(
        filepath,
        media_type="application/octet-stream",
        filename=os.path.basename(filepath),
    )
```

---

## 📄 ВЕБ-ИНТЕРФЕЙС (index.html — СТРУКТУРА)

### HTML структура

```html
<!DOCTYPE html>
<html>
<head>
    <title>AWG Panel</title>
    <!-- Стили: простой CSS (светлая тема, таблицы, кнопки) -->
    <style>
        body { font-family: monospace; background: #f5f5f5; }
        table { border-collapse: collapse; width: 100%; background: white; }
        th, td { border: 1px solid #ddd; padding: 8px; text-align: left; }
        th { background: #333; color: white; }
        .btn { padding: 5px 10px; cursor: pointer; border: 1px solid #999; }
        .modal { display: none; position: fixed; top: 50%; left: 50%; ... }
        .status-online { color: green; }
        .status-offline { color: red; }
    </style>
</head>
<body>
    <h1>AWG VPN Panel</h1>

    <!-- Server Info -->
    <h2>Server</h2>
    <table id="server-table">
        <tr><th>Interface</th><td>awg0</td></tr>
        <tr><th>Public Key</th><td id="server-pubkey">...</td></tr>
        <tr><th>Listen Port</th><td id="server-port">53602</td></tr>
        <tr><th>Subnet</th><td>10.99.99.0/24, fd42:42:42::/64</td></tr>
        <tr><th>Endpoint</th><td id="server-endpoint">198.51.100.1:53602</td></tr>
    </table>

    <!-- Clients -->
    <h2>Clients</h2>
    <form id="add-client-form">
        <input type="text" id="client-name" placeholder="Client name" required>
        <button type="submit">+ Add Client</button>
    </form>
    <table id="clients-table">
        <thead>
            <tr><th>Name</th><th>IPv4</th><th>IPv6</th><th>Config</th><th>Agent</th><th>Actions</th></tr>
        </thead>
        <tbody id="clients-tbody"></tbody>
    </table>

    <!-- Agents -->
    <h2>Agents</h2>
    <table id="agents-table">
        <thead>
            <tr><th>Name</th><th>IP</th><th>Status</th><th>Actions</th></tr>
        </thead>
        <tbody id="agents-tbody"></tbody>
    </table>

    <!-- Модальные окна -->
    <div id="config-modal" class="modal">
        <pre id="config-text"></pre>
    </div>
    <div id="qr-modal" class="modal">
        <img id="qr-image" src="">
    </div>
    <div id="ssh-modal" class="modal">
        <pre id="ssh-text"></pre>
    </div>

    <script>
        // JavaScript (смотри ниже)
    </script>
</body>
</html>
```

### JavaScript логика

```javascript
// Auto-refresh каждые 10 секунд
async function refreshStatus() {
    try {
        const resp = await fetch('/api/status');
        const data = await resp.json();
        updateServerTable(data.server);
        updateClientsTable(data.clients);
    } catch(e) {
        console.error('Status refresh failed:', e);
    }
}

async function refreshAgents() {
    try {
        const resp = await fetch('/api/agents');
        const data = await resp.json();
        updateAgentsTable(data.agents);
    } catch(e) {
        console.error('Agents refresh failed:', e);
    }
}

// Auto-refresh
setInterval(refreshStatus, 10000);
setInterval(refreshAgents, 10000);
refreshStatus();
refreshAgents();

// Add client
document.getElementById('add-client-form').onsubmit = async (e) => {
    e.preventDefault();
    const name = document.getElementById('client-name').value;
    const resp = await fetch('/api/clients', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({name}),
    });
    if (resp.ok) {
        document.getElementById('client-name').value = '';
        refreshStatus();
    } else {
        alert('Failed to create client');
    }
};

// Actions
async function showConfig(name) { ... }
async function downloadConfig(name) { ... }
async function showQR(name) { ... }
async function buildAgent(name) { ... }
async function downloadAgent(name) { ... }
async function showSSH(name) { ... }
async function deleteClient(name) { ... }
async function deleteAgent(name) { ... }
```

---

## 🌐 NGINX КОНФИГ (ПОЛНЫЙ)

```nginx
# /etc/nginx/sites-enabled/default

# ====== Порт 80 ======
server {
    listen 80;
    server_name vpn.example.com;

    # Heartbeat endpoint (без auth, прокси на FastAPI)
    location /api/agents/heartbeat {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    # ACME challenge для Let's Encrypt
    location ~ /.well-known/acme-challenge {
        root /var/www/html;
    }

    # Всё остальное → редирект на HTTPS (кроме heartbeat)
    location / {
        return 301 https://$host$request_uri;
    }
}

# ====== Порт 443 (HTTPS) ======
server {
    listen 443 ssl http2;
    server_name vpn.example.com;

    # Let's Encrypt сертификаты
    ssl_certificate /etc/letsencrypt/live/vpn.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/vpn.example.com/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    # Basic Auth для всей панели
    auth_basic "AWG Panel";
    auth_basic_user_file /etc/nginx/.htpasswd;

    # Share endpoint — без Basic Auth!
    location /api/share/ {
        auth_basic off;
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    # Статические файлы агентов (скачивание .exe)
    location /agents/ {
        alias /opt/awg-web/agents/;
    }

    # Основной прокси на FastAPI
    location / {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 90s;
        proxy_connect_timeout 90s;
        proxy_send_timeout 90s;

        # Для long-polling heartbeat
        proxy_buffering off;
    }
}

# ====== Порт 8585 — HTTPS + Basic Auth, прокси на 127.0.0.1:8586 ======
server {
    listen 8585 ssl http2;
    server_name vpn.example.com;

    ssl_certificate /etc/letsencrypt/live/vpn.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/vpn.example.com/privkey.pem;

    auth_basic "Restricted";
    auth_basic_user_file /etc/nginx/.htpasswd;

    location / {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

### Создание .htpasswd

```bash
# Логин: ADMIN, пароль: sTr0nG!pAsS#9
htpasswd -c /etc/nginx/.htpasswd ADMIN
# Вводим пароль
```

---

## ⚙️ SYSTEMD СЕРВИС

```ini
# /etc/systemd/system/awg-web.service
[Unit]
Description=AmneziaWG Web Panel
After=network.target amneziawg.service
Wants=amneziawg.service

[Service]
Type=simple
User=root
WorkingDirectory=/opt/awg-web
ExecStart=/opt/awg-web/.venv/bin/uvicorn main:app \
    --host 127.0.0.1 \
    --port 8586 \
    --log-level info \
    --timeout-keep-alive 75
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONPATH=/opt/awg-web

# Логи
StandardOutput=append:/opt/awg-web/awg-web.log
StandardError=append:/opt/awg-web/awg-web.log

[Install]
WantedBy=multi-user.target
```

---

## 🚀 DEPLOY.SH — ПОЛНАЯ ЛОГИКА

```bash
#!/bin/bash
set -e

echo "=== AmneziaWG Full Stack Deployment ==="
echo ""

# === Ввод параметров ===
read -p "Server public IP: " SERVER_IP
read -p "AWG listen port [53602]: " AWG_PORT
read -p "IPv4 subnet [10.99.99.0/24]: " IPV4_SUBNET
read -p "IPv6 subnet [fd42:42:42::/64]: " IPV6_SUBNET
read -p "DNS primary [1.1.1.1]: " DNS1
read -p "DNS secondary [1.0.0.1]: " DNS2
read -p "Domain (for Let's Encrypt, or empty for self-signed): " DOMAIN
read -p "Web panel username [admin]: " WEB_USER
read -s -p "Web panel password: " WEB_PASS
echo ""
read -p "AWG Jc [10]: " JC
read -p "AWG Jmin [50]: " JMIN
# ... остальные параметры

# === Установка пакетов ===
apt update
apt install -y make gcc net-tools resolvconf git python3 python3-pip \
    python3-venv nginx certbot qrencode

# === Сборка AmneziaWG из исходников ===
KERNEL_VER=$(uname -r)
apt install -y linux-headers-${KERNEL_VER}

echo ">>> Сборка amneziawg-linux-kernel-module..."
mkdir -p ~/awg-src
cd ~/awg-src
git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-linux-kernel-module.git

cd ~/awg-src/amneziawg-linux-kernel-module/src
make dkms-install
dkms add -m amneziawg -v 1.0.0
dkms build -m amneziawg -v 1.0.0
dkms install -m amneziawg -v 1.0.0

echo ">>> Сборка amneziawg-tools..."
cd ~/awg-src
git clone --depth 1 https://github.com/amnezia-vpn/amneziawg-tools.git
cd amneziawg-tools/src
make
make install
cd ~

# === Установка Go ===
wget -q "https://go.dev/dl/go1.23.0.linux-amd64.tar.gz"
tar -C /usr/local -xzf go1.23.0.linux-amd64.tar.gz
export PATH=$PATH:/usr/local/go/bin

# === Sysctl ===
cat >> /etc/sysctl.conf <<EOF
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv4.conf.all.proxy_arp=1
EOF
sysctl -p

# === Создание AWG интерфейса ===
ip link add dev awg0 type awg
ip addr add 10.99.99.1/24 dev awg0
ip addr add fd42:42:42::1/64 dev awg0
ip link set awg0 up

# === Настройка AWG ===
awg genkey | tee /etc/amnezia/amneziawg/privatekey | awg pubkey > /etc/amnezia/amneziawg/publickey
awg set awg0 private-key /etc/amnezia/amneziawg/privatekey
awg set awg0 listen-port $AWG_PORT
awg set awg0 jc $JC
awg set awg0 jmin $JMIN
# ... остальные параметры

# === Сохранение params ===
cat > /etc/amnezia/amneziawg/params <<EOF
Jc=$JC
Jmin=$JMIN
Jmax=$JMAX
S1=$S1
S2=$S2
S3=$S3
S4=$S4
H1=$H1
H2=$H2
H3=$H3
H4=$H4
I1=$I1
I2=$I2
I3=$I3
I4=$I4
I5=$I5
EOF

# === Python venv ===
cd /opt/awg-web
python3 -m venv .venv
source .venv/bin/activate
pip install fastapi uvicorn python-multipart jinja2 paramiko aiofiles

# === Настройка nginx ===
# ... создание конфига из шаблона ...

# === Let's Encrypt (если домен указан) ===
if [ -n "$DOMAIN" ]; then
    certbot --nginx -d $DOMAIN --non-interactive --agree-tos -m admin@$DOMAIN
fi

# === Systemd сервис ===
systemctl daemon-reload
systemctl enable awg-web
systemctl start awg-web

echo ""
echo "=== Deployment complete ==="
echo "Web panel: https://$DOMAIN/"
echo "Username: $WEB_USER"
echo "Password: $WEB_PASS"
echo "AWG port: $AWG_PORT"
echo "Subnet: $IPV4_SUBNET, $IPV6_SUBNET"
```

---

## 🐛 ПОЛНЫЙ СПИСОК ПРОБЛЕМ И РЕШЕНИЙ (С ПРИМЕРАМИ)

### 1. Windows /32 route

**Симптом:** Агент запускается, но не может пинговать сервер через туннель.

**Диагностика:**
```bash
# На сервере — клиент есть?
awg show all dump | grep 10.99.99.2

# На клиенте (Windows) — есть ли маршрут?
route print -4 | findstr 10.66.66
# С /32: маршрута нет
# С /24: 10.66.66.0 255.255.255.0 On-link  10.66.66.x  1  awg0
```

**Решение:** Address = `10.66.66.x/24`, НЕ `/32`.

### 2. process substitution в sh

**Симптом:** `awg set` падает с ошибкой при использовании `<(echo ...)`.

**Причина:** `/bin/sh` на Ubuntu не поддерживает `<( )` (bashism).

**Ошибочный код:**
```bash
awg set awg0 peer $pub preshared-key <(echo $ps) allowed-ips $ip
# /bin/sh: Syntax error: "(" unexpected
```

**Правильный код (Python):**
```python
with tempfile.NamedTemporaryFile(mode='w', delete=False) as f:
    f.write(preshared_key)
    tmpfile = f.name
subprocess.run(["awg", "set", "awg0", "peer", pub, "preshared-key", tmpfile, ...])
os.unlink(tmpfile)
```

### 3. amneziawg-go v0.2.20+ ломает AWG 2.0

**Симптом:** UAPI set конфига не принимает S3, S4, I1.

**Причина:** В v0.2.20 изменили формат UAPI, убрали поддержку старых полей.

**Решение:** Пин на v0.2.19. В `build_agent.py` принудительно:

```python
go_mod_content = """
module agent
go 1.23
require github.com/amnezia-vpn/amneziawg-go v0.2.19
...
"""
with open(f"{agent_src}/go.mod", "w") as f:
    f.write(go_mod_content)
```

### 4. SSH bind до создания интерфейса

**Симптом:** Агент запущен, но SSH порт не открыт.

**Причина:** `net.Listen("tcp", ":22")` падает, т.к. TUN интерфейс ещё не получил IP.

**Решение:** Retry 20×500ms:

```go
var listener net.Listener
for i := 0; i < 20; i++ {
    listener, err = net.Listen("tcp", ":22")
    if err == nil {
        break
    }
    time.Sleep(500 * time.Millisecond)
}
```

### 5. qrencode без вывода

**Симптом:** QR-эндпоинт возвращает пустой ответ.

**Причина:** `qrencode -s 8 -t PNG` по умолчанию пишет в файл, не в stdout.

**Решение:** `qrencode -s 8 -t PNG -o -`. Флаг `-o -` обязателен для stdout.

### 6. Пайпы в SSH exec

**Симптом:** Команда с `|` возвращает ошибку или не работает.

**Механизм:** Go `exec.Command("cmd.exe", "/C", cmd)` → cmd.exe получает `"cmd.exe" /C "echo test | Out-Printer Name"`. Внешние кавычки от Go (`\"`) интерпретируются cmd.exe как часть команды.

**Решение:** PowerShell `-EncodedCommand`:
```python
ps = "echo test | Out-Printer 'Name'"
b64 = base64.b64encode(ps.encode("utf-16le")).decode()
ssh.exec_command(f"powershell -EncodedCommand {b64}")
```

### 7. Печать — кракозябры (CP866 vs 1251)

**Симптом:** Вместо русского текста — символы из другой кодировки.

**Причина:** `cmd /c echo Привет` → CP866. `Out-Printer` → Windows-1251.

**Решение:** Запись UTF-8 файла через PowerShell:
```powershell
[IO.File]::WriteAllText("$env:TEMP\file.txt", $text, [Text.Encoding]::UTF8)
Get-Content "$env:TEMP\file.txt" -Encoding UTF8 | Out-Printer -Name "Printer Name"
```

### 8. Мобильные приложения не открывают конфиг

**Симптом:** Конфиг с S3/S4/I1 не импортируется в мобильный AmneziaVPN.

**Решение:** Добавить параметр `?compat=true`:

```python
@app.get("/api/clients/{name}/config")
async def client_config(name: str, compat: bool = False):
    config_text = read_config(name)
    if compat:
        # Удаляем строки, несовместимые с мобильными клиентами
        lines = config_text.splitlines()
        lines = [l for l in lines if not any(
            l.strip().startswith(x) for x in ["S3", "S4", "I1", "I2", "I3", "I4", "I5"]
        )]
        config_text = "\n".join(lines)
    return Response(content=config_text, media_type="text/plain")
```

### 9. Регистрация через awg set — только runtime

**Симптом:** После перезапуска AWG интерфейса пиры пропадают.

**Причина:** `awg set` модифицирует только runtime-конфигурацию в ядре.

**Решение:** Всегда дублировать изменения в `/etc/amnezia/amneziawg/awg0.conf`.

### 10. Кросс-компиляция без CGO

**Симптом:** `go build` падает с ошибками про gcc/mingw.

**Причина:** `CGO_ENABLED=1` требует кросс-компилятор C для Windows.

**Решение:** `CGO_ENABLED=0` — чистый Go без C-зависимостей:
```bash
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -ldflags="-s -w" -o agent.exe
```

### 11. go mod tidy не находит v0.2.19

**Симптом:** `go mod tidy` падает, т.к. v0.2.19 не в go.sum.

**Решение:** Принудительно:
```bash
go mod edit -require github.com/amnezia-vpn/amneziawg-go@v0.2.19
go mod download github.com/amnezia-vpn/amneziawg-go@v0.2.19
```

### 12. loadParams не вызывается до manageMenu

**Симптом:** После перезагрузки сервера или рестарта FastAPI веб-панель не видит AWG параметры (Jc, Jmin, S1 и т.д.).

**Причина:** Функция `loadParams()` не вызывается перед `manageMenu()`. Параметры из `/etc/amnezia/amneziawg/params` не загружаются, и переменные `SERVER_AWG_CONF`, `SERVER_AWG_NIC` остаются пустыми.

**Решение:**
```python
# В main.py — вызывать loadParams() на startup
@app.on_event("startup")
async def startup():
    load_params()  # ← обязательно до manageMenu
    start_cleanup_thread()
```

### 13. Префикс awg0-client- в именах конфигов

**Симптом:** Конфиги клиентов сохраняются с устаревшим префиксом `awg0-client-{name}.conf` вместо `{name}.conf`.

**Причина:** Код использовал старый шаблон `f"awg0-client-{name}.conf"`.

**Решение:** Заменить на `f"{name}.conf"`:
```python
fpath = f"/tmp/{name}.conf"
return FileResponse(fpath, filename=f"{name}.conf", media_type="application/octet-stream")
```

---

## 💡 ПОЛЕЗНЫЕ КОМАНДЫ

### AWG

```bash
# Статус
awg show awg0
awg show all dump
awg show awg0 dump
awg show awg0 transfer  # трафик по пирам

# Ядро
ip addr show awg0
ip link show awg0
ip route show | grep awg0

# Параметры
cat /etc/amnezia/amneziawg/params
cat /etc/amnezia/amneziawg/awg0.conf
```

### Systemd

```bash
systemctl status awg-web
systemctl restart awg-web
systemctl stop awg-web
journalctl -u awg-web -n 100 --no-pager -f
```

### Логи

```bash
tail -f /opt/awg-web/awg-web.log
grep -i error /opt/awg-web/awg-web.log
```

### Nginx

```bash
nginx -t
systemctl reload nginx
systemctl restart nginx
cat /etc/nginx/sites-enabled/default
```

### Python/FastAPI

```bash
# Прямой запуск (для отладки):
/opt/awg-web/.venv/bin/uvicorn main:app --host 0.0.0.0 --port 8586 --reload

# Проверка API:
curl -u ADMIN:sTr0nG!pAsS#9 https://vpn.example.com/api/status
curl -u ADMIN:sTr0nG!pAsS#9 https://vpn.example.com/api/agents
```

---

## 🔐 CREDENTIALS (PRODUCTION)

| Ресурс | Хост | Порт | Логин | Пароль |
|--------|------|------|-------|--------|
| SSH сервер | 198.51.100.1 | 22 | root | xKq7mPn2RsT5 |
| Веб-панель | vpn.example.com | 443 | ADMIN | sTr0nG!pAsS#9 |
| AWG | 198.51.100.1 | 53602 | — | — |
| Агент client01 | 10.99.99.2 | 22 | client01 | aG0eNt#SeCrEt7 |

---

## 📁 ВАЖНЫЕ ФАЙЛЫ

| Файл | Назначение |
|------|-----------|
| `/opt/awg-web/main.py` | FastAPI приложение |
| `/opt/awg-web/awg_manager.py` | Управление AWG |
| `/opt/awg-web/build_agent.py` | Сборка агента .exe |
| `/opt/awg-web/templates/index.html` | Веб-интерфейс |
| `/opt/awg-web/agents/ssh_client01.json` | SSH credentials агента |
| `/opt/awg-web/agents/client01.exe` | Бинарник агента |
| `/opt/awg-web/agents/desktop_client01.png` | Скриншот |
| `/etc/amnezia/amneziawg/awg0.conf` | AWG конфиг |
| `/etc/amnezia/amneziawg/params` | AWG 2.0 параметры |
| `/etc/nginx/sites-enabled/default` | Nginx конфиг |
| `/etc/nginx/.htpasswd` | Basic Auth файл |
| `/root/client01.conf` | Клиентский конфиг (backup) |
| `/etc/systemd/system/awg-web.service` | Systemd сервис |
| `C:\all\awg-deploy\deploy.sh` | Скрипт развёртывания |
| `C:\all\awg-deploy\AWG_SKILL.md` | SKILL-документ |
| `C:\all\awg-deploy\AWG_PROMPT.md` | Данный PROMPT-документ |
