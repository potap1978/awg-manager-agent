<p align="center">
  <img src="https://img.shields.io/badge/AmneziaWG-2.0-brightgreen" alt="AWG 2.0">
  <img src="https://img.shields.io/badge/Ubuntu-24.04-orange" alt="Ubuntu">
  <img src="https://img.shields.io/badge/Windows-10%2F11-blue" alt="Windows">
  <img src="https://img.shields.io/badge/Go-Agent-00ADD8" alt="Go">
  <img src="https://img.shields.io/badge/license-MIT-green" alt="License">
</p>

<h1 align="center">awg-manager-agent</h1>
<p align="center"><b>AmneziaWG Full Stack</b><br>
Сервер развёртывания, веб-панель управления и Windows-агент для удалённого администрирования</p>

---

## Зачем это?

Удалённое администрирование Windows-машин — это всегда проблема:

- **RDP** — не работает за NAT, требует проброса портов, небезопасен на прямом IP
- **TeamViewer/AnyDesk** — зависимость от стороннего сервера, лицензии, медленно
- **OpenVPN/WireGuard** — не имеют обфускации, блокируются провайдерами, нет встроенного управления
- **SSH на Windows** — OpenSSH Server поднимать сложно, нет автоматического туннеля

### Что предлагает этот проект

**AmneziaWG** — форк WireGuard с обфускацией трафика (J, S, H, I параметры). Он выглядит как случайный трафик и не блокируется DPI.

Проект объединяет три компонента в одну экосистему:

| Компонент | Назначение |
|-----------|------------|
| `awg-manager.sh` | Один скрипт — установка сервера, управление клиентами, AWG 2.0 параметры |
| **Web Panel** (FastAPI + nginx) | Веб-интерфейс: добавить клиента, скачать конфиг, QR-код, собрать агента |
| **Windows Agent** (Go) | Скомпилированный `.exe` — поднимает AWG туннель и SSH-сервер на Windows |

---

## Как это работает

```
[Вы] ———(браузер)———→ [nginx :443/:8585] ———(auth)———→ [FastAPI :8586]
                                                              │
                                                     AWG tunnel :53602
                                                              │
                                              ┌────────────────┴────────────────┐
                                              │                               │
                                   [Клиент: конфиг + QR]          [Windows Agent :22]
                                                                         │
                                                              cmd / PowerShell
                                                                         │
                                                           Удалённое управление
```

Вы заходите в веб-панель, создаёте клиента, скачиваете конфиг. На Windows запускаете агент — он сам поднимает туннель и открывает SSH. Всё. Дальше вы управляете Windows-машиной как своим Linux-сервером — через SSH.

---

## Возможности

### 🔧 Сервер (awg-manager.sh)
- Полная установка AmneziaWG 2.0 с нуля
- Интерактивное меню на 14 опций
- Генерация H1–H4 (рандомные непересекающиеся диапазоны)
- Настройка I1–I5 (DNS-over-HTTPS поверх AWG)
- Let's Encrypt / self-signed SSL
- Смена порта веб-панели
- Смена пароля Basic Auth
- Бэкап и восстановление
- Рестарт сервисов, просмотр логов

### 🌐 Веб-панель (FastAPI + nginx)
- HTTPS + Basic Auth (nginx auth_basic)
- Список клиентов: статус, handshake, transfer
- Добавление/удаление клиентов
- Просмотр конфига (с мобильной версией)
- Скачивание конфига
- QR-код (qrencode PNG)
- Сборка Windows Agent `.exe`
- SSH credentials (логин/пароль)
- Статус агента: онлайн/офлайн, зелёный/красный индикатор

### 🪟 Windows Agent (Go)
- Собирается в один `.exe` (никаких зависимостей)
- Поднимает AWG-туннель (wintun)
- **SSH-сервер** — вход по паролю, cmd-сессии
- Работает через NAT и фаерволы
- Автоматически переподключается
- Создаёт скриншот рабочего стола при сборке

---

## Архитектура

```
┌──────────────────────────────────────────────────────────────────┐
│                       Ubuntu Server 24.04                        │
│                                                                  │
│  ┌──────────┐    ┌──────────┐    ┌─────────────────────────────┐ │
│  │  nginx   │───►│  FastAPI │    │     /etc/amnezia/amneziawg  │ │
│  │  :80     │    │  :8586   │    │     ├── awg0.conf            │ │
│  │  :443    │    └──────────┘    │     ├── params               │ │
│  │  :8585   │         │         │     └── presharedkey-*        │ │
│  └──────────┘         │         └─────────────────────────────┘ │
│       │               │                                          │
│       ▼               ▼                                          │
│  auth_basic      /opt/awg-web/                                   │
│  .htpasswd       ├── main.py                                     │
│                  ├── awg_manager.py                               │
│                  ├── build_agent.py                               │
│                  ├── templates/index.html                         │
│                  ├── clients/  (конфиги *.conf)                   │
│                  └── agents/   (.exe + ssh_*.json)               │
│                                                                  │
│  ┌─────────────────────────────────────────────────────────────┐ │
│  │              AWG tunnel (awg0) :53602                       │ │
│  │  ┌─── awg set awg0 peer ... ────►  10.66.66.0/24           │ │
│  └─────────────────────────────────────────────────────────────┘ │
└──────────────────────────────────────────────────────────────────┘
                           │
                    AWG tunnel (awg0)
                           │
              ┌────────────┴────────────┐
              │     Windows 10/11        │
              │                         │
              │  ┌───────────────────┐  │
              │  │  Agent (.exe)     │  │
              │  │  ├── AWG tunnel   │  │
              │  │  ├── SSH :22      │  │
              │  │  └── auto-reconnect│  │
              │  └───────────────────┘  │
              │                         │
              │  SSH: admin@10.66.66.x  │
              │  cmd / PowerShell       │
              └─────────────────────────┘
```

---

## Порты

| Порт | Протокол | Назначение |
|------|----------|------------|
| 80 | TCP | HTTP — ACME Let's Encrypt, редирект на HTTPS |
| 443 | TCP | HTTPS + Basic Auth → прокси на `127.0.0.1:8586` |
| 8585 | TCP | HTTPS + Basic Auth → прокси на `127.0.0.1:8586` |
| 8586 | TCP | FastAPI uvicorn (только localhost, без auth) |
| 22 | TCP | SSH — Windows Agent (на стороне клиента) |
| 53602 | UDP | AWG listen port (настраиваемый) |

---

## Быстрый старт

```bash
bash <(curl -sL https://github.com/potap1978/awg-manager-agent/raw/main/awg-manager.sh)
```

Скрипт сам определит OS, установит зависимости, AmneziaWG, настроит nginx, FastAPI, и покажет меню.

### Требования

- **Ubuntu 24.04** / Debian 12 / Fedora 39+ / CentOS 9+
- **root** (sudo)
- **Windows 10 или 11** (для агента)
- **Домен** (рекомендуется для Let's Encrypt)

---

## Структура репозитория

```
awg-manager-agent/
├── awg-manager.sh        # Главный скрипт (установка + управление)
├── README.md             # Этот файл
├── AWG_PROMPT.md         # Полный system prompt
└── AWG_SKILL.md          # Skill-документация
```

Внутри `awg-manager.sh` встроены heredocs (автоматически синхронизируются):

| Файл | Роль |
|------|------|
| `awg_manager.py` | Библиотека управления AWG (Python) |
| `main.py` | FastAPI приложение (веб-панель) |
| `build_agent.py` | Сборщик Go-агента |
| `templates/index.html` | Веб-интерфейс (HTML/CSS/JS) |

---

## Технологии

| Компонент | Стек |
|-----------|------|
| **OS** | Ubuntu 24.04 |
| **VPN** | AmneziaWG 2.0 (ядро), `amneziawg-go` v0.2.19 |
| **Web Server** | nginx + auth_basic + SSL |
| **Backend** | FastAPI (Python 3.12), uvicorn |
| **Agent** | Go 1.22+, `golang.org/x/crypto/ssh`, Wintun |
| **UI** | HTML, CSS, JavaScript (vanilla) |
| **TLS** | Let's Encrypt / self-signed |

---

## Лицензия

MIT
