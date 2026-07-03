# AmneziaWG Full Stack Skill (Ubuntu 24.04 + Windows Agent)

## Architecture

```
[Internet] ←→ [Ubuntu Server 24.04] ←AWG tunnel→ [Windows PC (Agent)]
                     │
               nginx :80  — heartbeat, ACME challenge
nginx :8585 — HTTPS + Basic Auth → FastAPI :8586
               nginx :443 — HTTPS + Basic Auth → FastAPI :8586
                     │
               FastAPI (main.py + awg_manager.py)
                     │
               awg (AmneziaWG kernel module) — интерфейс awg0
```

**Ключевые принципы:**

- **ТОЛЬКО AmneziaWG**, НИКАКОГО WireGuard. Никаких `wg`, `wg-quick`, `wireguard` — ни в коде, ни в командах, ни в конфигах.
- **AllowedIPs** = `10.99.99.0/24, fd42:42:42::/64` (только туннельная подсеть). **НИКОГДА** `0.0.0.0/0, ::/0`.
- **Address клиента = /24** (`10.66.66.x/24`), НЕ `/32`. Windows не добавляет connected route для `/32`.
- **amneziawg-go строго v0.2.19**. Более новые версии ломают AWG 2.0.
- **SSH в агенте** — парольная аутентификация (Go `golang.org/x/crypto/ssh`), НЕ ключи.
- **S3, S4** обязательны. **I1-I5** — только если заданы (опционально, включаются в UAPI по наличию).
- **Печать/команды с пайпами** — только PowerShell `-EncodedCommand` (base64 UTF-16LE). Никогда `cmd /c` с `|`.

## Параметры AWG 2.0

Все параметры обязательны. S3/S4/I1-I5 поддерживаются начиная с `amneziawg-go@v0.2.19`:

```ini
# /etc/amnezia/amneziawg/params
Jc=10
Jmin=50
Jmax=1000
S1=26
S2=45
S3=129
S4=21
H1=<random1>
H2=<random2>
H3=<random3>
H4=<random4>
```

Где H1-H4 — случайные 32-битные числа в десятичном формате (например `189274651-189274651`).
I1-I5 — двоичные конфигурации в hex, генерируемые при первом запуске AWG.

В UAPI эти параметры передаются в hex-формате (base64 → hex конвертация).

## Структура файлов на сервере

```
/etc/amnezia/amneziawg/
  ├── params              # Параметры AWG в формате KEY=VALUE
  └── awg0.conf           # [Interface] + [Peer]... блоки

/opt/awg-web/
  ├── main.py             # FastAPI приложение: эндпоинты, share, cleanup thread
  ├── awg_manager.py      # Класс AWGManager: CRUD клиентов через awg set/remove
  ├── build_agent.py      # Сборщик Go-агента: template → go build → .exe
  ├── templates/
  │   └── index.html      # Веб-интерфейс (HTML+JS, таблицы, кнопки, модалки)
  ├── agents/             # Скомпилированные .exe + ssh_*.json credentials
  ├── agent_src/          # Временная директория для сборки Go
  │   ├── main.go         # Шаблон агента (с плейсхолдерами)
  │   ├── go.mod
  │   └── go.sum
  └── wintun.dll          # wintun драйвер (не копируется в agent_src, встраивается в .exe)
```

## API Эндпоинты (FastAPI :8586)

### Status & Web UI

| Метод | Путь | Аутентификация | Описание |
|-------|------|----------------|----------|
| GET | `/` | Basic Auth | Веб-панель (HTML) |
| GET | `/api/status` | Basic Auth | Статус сервера, клиенты, агенты (JSON) |

### Clients

| Метод | Путь | Описание |
|-------|------|----------|
| POST | `/api/clients` | `{"name":"client01"}` → создаёт клиента, peer, конфиг |
| DELETE | `/api/clients/{name}` | Удаляет peer из ядра + из конфига + все файлы |
| GET | `/api/clients/{name}/config` | Текст .conf в ответе |
| GET | `/api/clients/{name}/config/download` | .conf файл для скачивания |
| GET | `/api/clients/{name}/config/qr` | PNG QR-код (qrencode) |

### Agents

| Метод | Путь | Описание |
|-------|------|----------|
| POST | `/api/clients/{name}/agent/build` | Сборка .exe (~60 сек, асинхронно) |
| GET | `/api/clients/{name}/agent/download` | Скачать агента .exe |
| GET | `/api/clients/{name}/agent/ssh` | JSON с SSH credentials |
| GET | `/api/agents` | Список всех агентов (имена, IP, статус) |
| DELETE | `/api/agents/{name}` | Удалить запись агента |

### System (без Basic Auth)

| Метод | Путь | Описание |
|-------|------|----------|
| POST | `/api/agents/heartbeat` | Heartbeat от агента (30 сек) |
| POST | `/api/share?file=PATH` | Создать временную ссылку (4 мин) |
| GET | `/api/share/{token}` | Скачать файл по временной ссылке |

## add_client() — полный алгоритм (awg_manager.py)

```python
# Упрощённая логика:
def add_client(name):
    # 1. Генерация ключей
    priv, pub = awg_genkey()       # private + public
    ps_priv, ps_pub = awg_genpsk() # preshared

    # 2. Выбор IP
    next_octet = next_free_ip(nic)  # первый свободный /24 в подсети
    ipv4 = f"10.66.66.{next_octet}/24"
    ipv6 = f"fd42:42:42::{next_octet}/64"

    # 3. Чтение /etc/amnezia/amneziawg/awg0.conf
    config = read_awg_conf()

    # 4. Добавление [Peer] в конфиг
    #    ВАЖНО: AllowedIPs в awg0.conf = /32 для IPv4, /128 для IPv6
    peer_block = f"""
# Name = {name}
[Peer]
PublicKey = {pub}
PresharedKey = {ps_priv}
AllowedIPs = {ipv4.split('/')[0]}/32,{ipv6.split('/')[0]}/128
"""
    config += peer_block
    write_awg_conf(config)

    # 5. Регистрация в ядре через ВРЕМЕННЫЙ ФАЙЛ
    #    НЕ через process substitution — /bin/sh не поддерживает <()
    with tempfile.NamedTemporaryFile(mode='w', delete=False) as f:
        f.write(ps_priv)
        tmpfile = f.name
    subprocess.run([
        "awg", "set", nic, "peer", pub,
        "preshared-key", tmpfile,
        "allowed-ips", f"{ipv4.split('/')[0]}/32,{ipv6.split('/')[0]}/128"
    ])
    os.unlink(tmpfile)

    # 6. Генерация клиентского конфига
    #    ВАЖНО: Address = /24, AllowedIPs = подсеть
    client_conf = f"""[Interface]
PrivateKey = {priv}
Address = {ipv4},{ipv6}
DNS = {dns}
Jc = {jc}
Jmin = {jmin}
Jmax = {jmax}
S1 = {s1}
S2 = {s2}
S3 = {s3}
S4 = {s4}
H1 = {h1}
H2 = {h2}
H3 = {h3}
H4 = {h4}
I1 = {i1}
I2 = {i2}
I3 = {i3}
I4 = {i4}
I5 = {i5}

[Peer]
PublicKey = {server_pub}
PresharedKey = {ps_pub}
AllowedIPs = 10.99.99.0/24, fd42:42:42::/64
Endpoint = {server_ip}:{server_port}
PersistentKeepalive = 25
"""
    save_client_conf(name, client_conf)

    # 7. SSH credentials (для будущего агента)
    ssh_pass = secrets.token_urlsafe(16)
    save_ssh_creds(name, ssh_pass)

    return {"name": name, "ipv4": ipv4, "ipv6": ipv6, ...}
```

**Детали:**

- `next_free_ip()` парсит `awg show all dump` (или `awg show awg0 dump`) чтобы найти занятые IP
- Если IP не определён (первый клиент) — стартует с `2` (`.1` — сам сервер)
- `awg set` НЕ поддерживает `/24` в allowed-ips — только `/32` и `/128`
- Пароль SSH credentials генерируется через `secrets.token_urlsafe(16)`

## revoke_client() — полный алгоритм (awg_manager.py)

```python
def revoke_client(name):
    # 1. Парсинг awg0.conf — поиск блока # Name = {name}
    #    Конфиг в формате INI: секции [Peer] разделяются пустыми строками
    blocks = parse_awg_conf_blocks()
    target = None
    for block in blocks:
        if f"# Name = {name}" in block:
            target = block
            break
    if not target:
        return {"error": "Client not found"}

    # 2. Извлечение публичного ключа из блока
    pubkey = extract_pubkey(target)

    # 3. Удаление из ядра
    subprocess.run(["awg", "set", nic, "peer", pubkey, "remove"])

    # 4. Удаление блока из конфига
    blocks.remove(target)
    write_awg_conf_blocks(blocks)

    # 5. Удаление файлов
    #    - /opt/awg-web/clients/{name}.conf
    #    - /opt/awg-web/agents/{name}.exe (если существует)
    #    - /opt/awg-web/agents/ssh_{name}.json (если существует)
    try_remove(f"/opt/awg-web/clients/{name}.conf")
    try_remove(f"/opt/awg-web/agents/{name}.exe")
    try_remove(f"/opt/awg-web/agents/ssh_{name}.json")

    return {"status": "ok", "peer_removed": pubkey}
```

**Важно:** `awg set ... peer ... remove` удаляет peer только из runtime (ядра). Если не удалить из awg0.conf, при перезапуске интерфейса peer появится снова.

## Сборка агента (build_agent.py)

### Go-шаблон агента (main.go)

Агент — Go-программа для Windows, которая:

1. **UAPI конфигурация** — подключается к `\\.\pipe\ProtectedPrefix\Nsi\AmneziaWG\awg0`
2. **Создание/Up интерфейса** — через `tun.CreateTUN(TUN_NAME, 1420)`
3. **Установка IP** — `netsh interface ip add address "awg0" 10.66.66.x/24`
4. **Маршруты** — для каждого AllowedIPs (кроме адреса самого интерфейса):

```go
// IPv4 route
cmd := exec.Command("netsh", "interface", "ip", "add", "route",
    "prefix=10.99.99.0/24", "interface="+TUN_NAME, "metric=1")
// fallback
cmd = exec.Command("route", "add", "10.66.66.0", "mask", "255.255.255.0", "0.0.0.0", "metric", "1")

// IPv6 route  
cmd = exec.Command("netsh", "interface", "ipv6", "add", "route",
    "fd42:42:42::/64", TUN_NAME, "metric=1")
// fallback
cmd = exec.Command("route", "add", "-6", "fd42:42:42::/64", "awg0", "metric", "1")
```

5. **SSH-сервер** (goroutine):

```go
func startSSH() {
    config := &ssh.ServerConfig{
        PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
            if c.User() == sshUsername && string(pass) == sshPassword {
                return nil, nil
            }
            return nil, fmt.Errorf("auth failed")
        },
    }
    // bind retry 20×500ms
    for i := 0; i < 20; i++ {
        listener, err = net.Listen("tcp", TUN_IP+":22")
        if err == nil {
            break
        }
        time.Sleep(500 * time.Millisecond)
    }
    // accept + handle connections
}
```

6. **SSH exec handler:**

```go
func handleExec(conn ssh.Conn, payload struct{ Command string }) {
    cmd := exec.Command("cmd.exe", "/C", payload.Command)
    // Если команда содержит пайпы — можно определить и переключиться
    // на PowerShell -EncodedCommand, но в реальности все сложные команды
    // уже передаются закодированными
    var stdout, stderr bytes.Buffer
    cmd.Stdout = &stdout
    cmd.Stderr = &stderr
    err := cmd.Run()
    // Отправка результата обратно через SSH канал
}
```

7. **Heartbeat** (goroutine):

```go
func startHeartbeat() {
    for {
        time.Sleep(30 * time.Second)
        http.PostForm(
            "http://server/api/agents/heartbeat",
            url.Values{"name": {clientName}, "ip": {localIP}},
        )
    }
}
```

### Компиляция

```python
# build_agent.py — ключевые шаги:
def build_agent(name):
    # 1. Подготовка agent_src
    shutil.copytree("agent_tmpl", agent_src_dir)

    # 2. Замена плейсхолдеров в main.go
    with open(f"{agent_src_dir}/main.go") as f:
        content = f.read()
    content = content.replace("CLIENT_NAME_PLACEHOLDER", name)
    content = content.replace("SERVER_PUB_IP_PLACEHOLDER", server_ip)
    # ... все остальные плейсхолдеры ...

    # 3. Встраивание wintun.dll
    with open("wintun.dll", "rb") as f:
        dll_b64 = base64.b64encode(f.read()).decode()
    content = content.replace("WINTUN_DLL_BASE64_PLACEHOLDER", dll_b64)
    # В Go: wintunDLL = decoded base64 → WriteFile → wintun.LoadFromDLL()

    with open(f"{agent_src_dir}/main.go", "w") as f:
        f.write(content)

    # 4. Pinned go.mod — ПРИНУДИТЕЛЬНО v0.2.19
    write_go_mod(f"""
module agent
go 1.21
require github.com/amnezia-vpn/amneziawg-go v0.2.19
// ... indirect deps ...
""")

    # 5. Кросс-компиляция
    env = os.environ.copy()
    env["GOOS"] = "windows"
    env["GOARCH"] = "amd64"
    env["CGO_ENABLED"] = "0"
    subprocess.run(["go", "mod", "tidy"], cwd=agent_src_dir, env=env)
    subprocess.run([
        "go", "build",
        "-ldflags=-s -w",
        "-o", f"/opt/awg-web/agents/{name}.exe",
    ], cwd=agent_src_dir, env=env)

    return f"/opt/awg-web/agents/{name}.exe"
```

**Важно:** `CGO_ENABLED=0` — обязателен для кросс-компиляции с Linux на Windows без mingw.

## SSH агента

### Подключение с сервера к агенту:

```python
import paramiko

ssh = paramiko.SSHClient()
ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())

# Чтение credentials из /opt/awg-web/agents/ssh_{name}.json
creds = json.load(open(f"/opt/awg-web/agents/ssh_{name}.json"))
# {"host": "10.66.66.x", "port": 22, "username": "...", "password": "..."}

ssh.connect(
    hostname=creds["host"],
    port=creds["port"],
    username=creds["username"],
    password=creds["password"],
    look_for_keys=False,
    allow_agent=False,
)

# ПРОСТАЯ команда (без пайпов):
stdin, stdout, stderr = ssh.exec_command("dir C:\\Users\\")
print(stdout.read().decode("cp866"))  # cmd.exe выдаёт CP866

# СЛОЖНАЯ команда (с пайпами) — через PowerShell -EncodedCommand:
# 1. Берём PowerShell команду
ps_command = """
Get-Process | Where-Object { $_.CPU -gt 10 } | Format-Table Name, CPU
"""
# 2. Кодируем в UTF-16LE → Base64
ps_bytes = ps_command.encode("utf-16le")
encoded = base64.b64encode(ps_bytes).decode()
# 3. Выполняем
cmd = f"powershell -NoProfile -EncodedCommand {encoded}"
stdin, stdout, stderr = ssh.exec_command(cmd)
print(stdout.read().decode("utf-8"))  # PowerShell выводит UTF-8
```

**Важно:** `ssh.exec_command()` в Go агенте делает `cmd.exe /C "{command}"`. Go оборачивает аргумент в `\"`, что ломает пайпы. Поэтому для пайпов — только PowerShell `-EncodedCommand`.

## Печать через SSH (детали)

### Проблема

```powershell
# НЕ РАБОТАЕТ — пайп ломается из-за \" от Go exec.Command
cmd /c echo "test" | Out-Printer -Name "Продажи-стол 2"
```

### Решение

```python
import base64

def print_via_ssh(ssh, printer_name, text):
    ps_script = f"""
$text = @"
{text}
"@
$file = "$env:TEMP\\print_job.txt"
[IO.File]::WriteAllText($file, $text, [Text.Encoding]::UTF8)
Get-Content $file -Encoding UTF8 | Out-Printer -Name "{printer_name}"
Remove-Item $file
"""
    # Кодируем в UTF-16LE → Base64
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -EncodedCommand {encoded}"
    stdin, stdout, stderr = ssh.exec_command(cmd)
    return stdout.read().decode(), stderr.read().decode()
```

**Почему не `cmd /c echo ... > file`?**
- Китайские/русские символы в CP866 конвертируются неправильно
- PowerShell `Out-Printer` ожидает Windows-1251, а `echo` из cmd выдаёт CP866
- Решение через UTF-8 файл гарантирует правильную кодировку

**Имена принтеров на клиенте:**
- `Продажи-стол 2`
- `Продажи стол 01`
- `Продажи 2 стол`
- `Продажи - 02`
- Все — `Canon Generic Plus UFR II V240`

## Скриншот через SSH (детали)

### PowerShell скрипт на клиенте

```powershell
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
$bitmap = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)
$stream = New-Object IO.MemoryStream
$bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
$bytes = $stream.ToArray()
$stream.Close()
$graphics.Dispose()
$bitmap.Dispose()

# Вывод base64 в stdout (только stdout!)
[Convert]::ToBase64String($bytes)
```

### Python на сервере — получение и сохранение

```python
import re, base64

def screenshot_via_ssh(ssh, name):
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
    encoded = base64.b64encode(ps_script.encode("utf-16le")).decode()
    cmd = f"powershell -NoProfile -EncodedCommand {encoded}"
    stdin, stdout, stderr = ssh.exec_command(cmd)
    output = stdout.read().decode()

    # Извлекаем PNG base64 (между iVBOR и знаком =/конца)
    match = re.search(r'(iVBOR[A-Za-z0-9+/=]+)', output)
    if not match:
        raise Exception("Screenshot failed")

    png_data = base64.b64decode(match.group(1))
    save_path = f"/opt/awg-web/agents/desktop_{name}.png"
    with open(save_path, "wb") as f:
        f.write(png_data)

    return save_path
```

## Share endpoint (детали)

### Создание временной ссылки

```python
@app.post("/api/share")
async def share_file(file: str):
    if not os.path.exists(file):
        return {"error": "File not found"}

    # Генерация токена
    token = secrets.token_urlsafe(24)
    expires_at = time.time() + 240  # 4 минуты

    # Сохраняем в shared_files[token] = (path, expires_at)
    shared_files[token] = (file, expires_at)

    return {
        "url": f"https://{domain}/api/share/{token}",
        "token": token,
        "expires_in": 240,
        "file": os.path.basename(file),
    }
```

### Скачивание

```python
@app.get("/api/share/{token}")
async def get_shared_file(token: str):
    if token not in shared_files:
        raise HTTPException(status_code=404, detail="Link expired or invalid")
    file_path, expires_at = shared_files[token]

    if time.time() > expires_at:
        del shared_files[token]
        try_remove(file_path)
        raise HTTPException(status_code=404, detail="Link expired")

    return FileResponse(file_path, media_type="application/octet-stream")
```

### Cleanup thread

```python
def cleanup_shared_files():
    while True:
        time.sleep(30)
        now = time.time()
        expired = [t for t, (_, exp) in shared_files.items() if now > exp]
        for token in expired:
            file_path, _ = shared_files.pop(token)
            try_remove(file_path)
```

### Nginx конфиг для share

```nginx
# Отключаем Basic Auth для share endpoint
location /api/share/ {
    auth_basic off;
    proxy_pass http://127.0.0.1:8586;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
}
```

### Nginx — полный конфиг

```nginx
# ====== Порт 80 — heartbeat + ACME ======
server {
    listen 80;
    server_name vpn.example.com;

    location /api/agents/heartbeat {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
    }

    location / {
        return 301 https://$host$request_uri;
    }

    location ~ /.well-known/acme-challenge {
        root /var/www/html;
    }
}

# ====== Порт 443 — основная панель ======
server {
    listen 443 ssl;
    server_name vpn.example.com;

    ssl_certificate /etc/letsencrypt/live/vpn.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/vpn.example.com/privkey.pem;

    auth_basic "Restricted";
    auth_basic_user_file /etc/nginx/.htpasswd;

    location /api/share/ {
        auth_basic off;
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
    }

    location /agents/ {
        alias /opt/awg-web/agents/;
    }

    location / {
        proxy_pass http://127.0.0.1:8586;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}

    # Port 8585 — HTTPS + Basic Auth, прокси на 127.0.0.1:8586
    server {
        listen 8585 ssl;
        server_name _;
        
        ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
        ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;
        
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

## UAPI конфигурация в агенте (Go)

```go
func uapiSetConfig(clientConf clientConfig) error {
    pipePath := `\\.\pipe\ProtectedPrefix\Nsi\AmneziaWG\awg0`
    conn, err := uapi.Dial(pipePath)
    if err != nil {
        return fmt.Errorf("UAPI dial: %w", err)
    }
    defer conn.Close()

    // Базовая конфигурация
    config := fmt.Sprintf(`set=0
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
`, b64ToHex(clientConf.PrivateKey),
        clientConf.ListenPort,
        hexJc, hexJmin, hexJmax, hexS1, hexS2, hexS3, hexS4,
        hexH1, hexH2, hexH3, hexH4,
        hexI1, hexI2, hexI3, hexI4, hexI5)

    err = uapi.SetConfig(conn, config)
    if err != nil {
        return fmt.Errorf("UAPI set config: %w", err)
    }

    // Peer
    peerConfig := fmt.Sprintf(`set=0
public_key=%s
preshared_key=%s
allowed_ip=%s
endpoint=%s:%d
persistent_keepalive_interval=25
`, b64ToHex(clientConf.ServerPubKey),
        b64ToHex(clientConf.PresharedKey),
        clientConf.AllowedIPs,
        clientConf.ServerIP, clientConf.ServerPort)

    err = uapi.SetConfig(conn, peerConfig)
    if err != nil {
        return fmt.Errorf("UAPI set peer: %w", err)
    }

    return nil
}
```

**Функция b64ToHex:**

```go
func b64ToHex(b64 string) string {
    decoded, err := base64.StdEncoding.DecodeString(b64)
    if err != nil {
        return ""
    }
    return hex.EncodeToString(decoded)
}
```

## Маршруты — детали

```go
func setupRoutes() {
    for _, route := range routes {
        if isIPv4(route) {
            // netsh — основной способ
            cmd := exec.Command("netsh", "interface", "ip", "add", "route",
                fmt.Sprintf("prefix=%s", route),
                "interface="+TUN_NAME,
                "metric=1")
            err := cmd.Run()
            if err != nil {
                // fallback на route add
                exec.Command("route", "add",
                    parseIPv4Network(route),
                    "mask", parseIPv4Mask(route),
                    "0.0.0.0",
                    "metric", "1").Run()
            }
        } else {
            cmd := exec.Command("netsh", "interface", "ipv6", "add", "route",
                route, TUN_NAME, "metric=1")
            err := cmd.Run()
            if err != nil {
                exec.Command("route", "add", "-6", route, "awg0",
                    "metric", "1").Run()
            }
        }
    }
}
```

## QR-код — детали

```python
@app.get("/api/clients/{name}/config/qr")
async def client_config_qr(name: str):
    config_path = f"/opt/awg-web/clients/{name}.conf"
    if not os.path.exists(config_path):
        raise HTTPException(status_code=404)

    # Читаем конфиг
    with open(config_path) as f:
        config_text = f.read()

    # Генерируем QR через qrencode
    proc = subprocess.run(
        ["qrencode", "-s", "8", "-t", "PNG", "-o", "-"],
        input=config_text.encode(),
        capture_output=True,
    )

    return Response(content=proc.stdout, media_type="image/png")
```

**Важно:** `-o -` обязателен. Без него qrencode пишет в файл, а не в stdout.

## Deploy.sh — структура

Скрипт интерактивный, задаёт вопросы и выполняет шаги:

```
1. Ввод IP сервера, порта AWG, подсети
   → по умолчанию: 53602, 10.99.99.0/24, fd42:42:42::/64

2. Параметры AWG 2.0
   → Jc, Jmin, Jmax, S1-S4 (с дефолтами 10/50/1000/26/45/129/21)
   → H1-H4 (рандомные, можно свои)
   → I1-I5 (можно оставить пустыми — сгенерятся)

3. DNS (по умолч. 1.1.1.1, 1.0.0.1)

4. Доменное имя (опционально)
   → если указано: certbot + nginx ssl
   → если нет: self-signed + nginx http

5. Логин/пароль веб-панели
   → для Basic Auth (.htpasswd)

6. Режим агента
   → встроенный SSH (пароль)
```

После ввода:
1. `apt install` всех зависимостей
2. Сборка AWG из исходников (ядро + tools)
3. Установка Go 1.23
4. sysctl настройки (forwarding, proxy_arp)
5. Создание и настройка `awg0` интерфейса
6. `awg set` всех параметров
7. Установка Python venv + FastAPI
8. Настройка nginx
9. Let's Encrypt + сертификаты
10. systemd сервис для awg-web

## Systemd service

```ini
# /etc/systemd/system/awg-web.service
[Unit]
Description=AWG Web Panel
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/awg-web
ExecStart=/opt/awg-web/.venv/bin/uvicorn main:app --host 127.0.0.1 --port 8586 --log-level info
Restart=on-failure
RestartSec=5
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
```

## Веб-интерфейс (index.html)

Одностраничное приложение (без фреймворков) с таблицами:

### Таблица Server
- Interface: awg0
- Public Key
- Listen Port
- Подсеть
- Endpoint

### Таблица Clients
- Имя
- IPv4 / IPv6 адрес
- Конфиг (кнопки: текст, скачать, QR)
- Агент (кнопки: собрать, скачать, SSH creds)
- Действия (удалить)

### Таблица Agents
- Имя
- IP
- Статус (online/offline на основе heartbeat)
- Действия (удалить)

### Модальные окна
- Показать конфиг
- Показать QR-код
- Показать SSH credentials
- Подтверждение удаления

### JavaScript
- `fetch('/api/status')` каждые 10 секунд (auto-refresh)
- `fetch('/api/agents')` каждые 10 секунд
- POST через fetch для создания/удаления/сборки

## Heartbeat (детали)

**Агент (Go) — каждые 30 сек:**

```go
func heartbeatLoop() {
    for {
        time.Sleep(30 * time.Second)
        resp, err := http.PostForm(
            fmt.Sprintf("http://%s/api/agents/heartbeat", serverDomain),
            url.Values{
                "name": {clientName},
                "ip":   {localIP},
            },
        )
        if err != nil {
            log.Printf("Heartbeat failed: %v", err)
        } else {
            resp.Body.Close()
        }
    }
}
```

**Сервер (FastAPI) — запись времени последнего heartbeat:**

```python
@app.post("/api/agents/heartbeat")
async def agent_heartbeat(name: str = Form(...), ip: str = Form(...)):
    agent_heartbeats[name] = {
        "ip": ip,
        "last_seen": time.time(),
    }
    return {"status": "ok"}
```

**Статус агента (GET /api/agents):**

```python
@app.get("/api/agents")
async def list_agents():
    agents = []
    for f in os.listdir("/opt/awg-web/agents"):
        if f.startswith("ssh_") and f.endswith(".json"):
            name = f[4:-5]  # ssh_name.json → name
            creds = json.load(open(f"/opt/awg-web/agents/{f}"))
            hb = agent_heartbeats.get(name, {})
            last_seen = hb.get("last_seen", 0)
            is_online = (time.time() - last_seen) < 60  # 30 сек × 2
            agents.append({
                "name": name,
                "ip": creds.get("host", hb.get("ip", "unknown")),
                "online": is_online,
                "last_seen": last_seen,
            })
    return {"agents": agents}
```

## Проблемы и решения (полный список)

| # | Проблема | Причина | Решение |
|---|----------|---------|---------|
| 1 | Windows не добавляет route для IP | Windows не создаёт connected route для /32 | Использовать /24 в Address клиента |
| 2 | awg set падает с process substitution | /bin/sh на Ubuntu не поддерживает <() | Временный файл для preshared-key |
| 3 | AWG 2.0 не работает с новым amneziawg-go | Новые версии ломают S3/S4/I1 | Pinned v0.2.19 в go.mod |
| 4 | SSH bind失敗 | Интерфейс ещё не получил IP | Retry 20×500ms |
| 5 | qrencode не выводит изображение | Без -o - пишет в файл | Всегда -o - |
| 6 | Пайпы (|) не работают через SSH | Go exec.Command оборачивает аргументы в \" | PowerShell -EncodedCommand |
| 7 | Печать даёт кракозябры | cmd → CP866, Out-Printer → 1251 | UTF-8 файл → Get-Content → Out-Printer |
| 8 | Конфиг не открывается в телефоне | S3/S4/I1 не поддерживаются клиентами | ?compat=true удаляет эти строки |
| 9 | Регистрация через awg set не постоянна | Только runtime, не сохраняется в конфиг | Одновременно править awg0.conf |
| 10 | Временные файлы накапливаются | Cleanup только по таймауту | Cleanup thread каждые 30 сек |
| 11 | Кросс-компиляция не работает | CGO_ENABLED=1 требует mingw | CGO_ENABLED=0 + ldflags=-s -w |
| 12 | go mod tidy не может найти v0.2.19 | go.sum не тот | Принудительно require + go mod download |

## Credentials (Production)

| Ресурс | Данные |
|--------|--------|
| Сервер SSH | `198.51.100.1:22` root / `xKq7mPn2RsT5` |
| AWG порт | `53602` |
| Подсеть | `10.99.99.0/24`, `fd42:42:42::/64` |
| Веб-панель | `https://vpn.example.com/` login: `ADMIN`, pass: `sTr0nG!pAsS#9` |
| Агент client01 | IP: `10.99.99.2`, SSH пароль: `aG0eNt#SeCrEt7` |
| AWG params | Jc=10, Jmin=50, Jmax=1000, S1=26, S2=45, S3=129, S4=21 |

## Быстрые команды проверки

```bash
# AWG
awg show awg0
awg show all dump
cat /etc/amnezia/amneziawg/awg0.conf
cat /etc/amnezia/amneziawg/params

# Сервис
systemctl status awg-web
journalctl -u awg-web -n 30 --no-pager
tail -20 /opt/awg-web/awg-web.log

# Сеть
ip addr show awg0
ip link show awg0

# Перезапуск
systemctl restart awg-web

# Nginx
nginx -t
systemctl reload nginx
```

### loadParams()
Читает `/etc/amnezia/amneziawg/params`, устанавливает `SERVER_AWG_CONF`, `SERVER_AWG_NIC` и все `SERVER_AWG_*` переменные. Вызывается перед `manageMenu()` из main.

### change_web_port()
Меняет внешний HTTPS порт (8585) на новый. Выполняет `sed` в nginx конфиге, проверяет `nginx -t`, перезагружает nginx.
