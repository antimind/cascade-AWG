# AmneziaWG 3.1: схема client → entry → exit

Скрипты разворачивают двухзвенную схему на **последних версиях AmneziaWG 3.1**:

```
клиент ──AWG 3.1 (UDP/443)──▶ entry VPS ──AWG 3.1 (UDP/51820)──▶ exit VPS ──▶ интернет
```

- `entry` — входная нода (обычно в РФ или рядом), принимает клиентов.
- `exit` — исходящая нода (за рубежом), выпускает трафик в интернет.
- Каждое плечо (client↔entry и entry↔exit) имеет **свои ключи, PSK и параметры обфускации**.
- На entry трафик клиентов маршрутизируется через `awg1` в тоннель до exit с помощью
  policy routing (`ip rule`/таблица 100), NAT (MASQUERADE) и `net.ipv4.ip_forward=1`.

## Версии AmneziaWG

Скрипт устанавливает и собирает из официального репозитория `amnezia-vpn`:

| Компонент | Тег |
|---|---|
| `amneziawg-tools` (`awg`, `awg-quick`) | `v3.1.20260812` |
| kernel module (DKMS) | `v3.1.20261113-02` |
| `amneziawg-go` (userspace fallback) | `v3.1.20261116` |

Теги актуальны на декабрь 2026. Их можно переопределить переменными окружения
`AWG_TOOLS_TAG`, `AWG_KMOD_TAG`, `AWG_GO_TAG` при запуске `deploy/install-amneziawg.sh`.

Используются возможности AmneziaWG 3.x:

- `S1–S4` (паддинги handshake/transport), `H1–H4` (диапазоны заголовков);
- `HeaderProtectionKey` (шифрование заголовков, требует `S1–S4 >= 12`);
- `RandomTrailers = on` с обеих сторон, `DisableCookies = on`;
- `Jc/Jmin/Jmax`, сигнатурные пакеты `I1/I2` (STUN Binding Request и DNS-запрос);
- рандомизированные тайминги (`RekeyAfterTime`, `RekeyTimeout`, `RejectAfterTime`,
  `KeepaliveTimeout`, `MaxHandshakeAttempts`);
- `PresharedKey` на обоих плечах.

> **Важно:** клиентский профиль содержит новые ключи AWG 3.1 (`RandomTrailers`,
> `DisableCookies`, `HeaderProtectionKey` и т.д.). Импортировать его нужно в клиент,
> который поддерживает AmneziaWG 3.1 (свежий AmneziaVPN / AWG-клиент). Старые клиенты
> AmneziaWG 1.x/2.x такой конфиг не поймут.

## Требования

- Два VPS с Linux (Ubuntu 22.04/24.04, Debian 12/13 или совместимый дистрибутив с apt/dnf).
  Для kernel module нужны `linux-headers` текущего ядра (скрипт установит сам).
- Доступ по SSH под `root` либо пользователь с `sudo` без пароля (вход по ключу/ssh-agent).
- На обоих VPS установлен `curl`, есть исходящий HTTPS.
- Внешний firewall / security group облака:
  - **entry**: входящий `UDP/<client-port>` (по умолчанию 443) с любых адресов;
  - **exit**: входящий `UDP/<exit-port>` (по умолчанию 51820) — желательно только с IP entry;
  - SSH-доступ с вашей машины.
- Если на VPS включён `ufw`, скрипт сам добавит разрешающие правила для UDP-портов.
  Облачные security groups (AWS/Azure/GCP/Selectel/Timeweb и т.п.) настраиваются вручную.

## Быстрый старт

Запускать нужно **со своей машины**, а не на VPS. Скрипт сам скопирует установщик,
установит AmneziaWG 3.1 на обе ноды, сгенерирует ключи/параметры и поднимет сервисы.

```bash
chmod +x deploy/install-amneziawg.sh deploy/deploy-chain.sh

./deploy/deploy-chain.sh \
  --entry root@ENTRY_IP \
  --exit  root@EXIT_IP \
  --entry-endpoint ENTRY_PUBLIC_IP \
  --exit-endpoint  EXIT_PUBLIC_IP \
  --client-name laptop
```

`--entry-endpoint` и `--exit-endpoint` можно не указывать, если SSH-таргет содержит
публичный IP/домен — они возьмутся из `--entry`/`--exit`.

Результат: файл `./out/laptop.conf` (права 600) — импортируйте его в клиент.

На Linux-клиенте с установленным AmneziaWG:

```bash
sudo cp out/laptop.conf /etc/amnezia/amneziawg/awg0.conf
sudo awg-quick up awg0
curl -4 ifconfig.me   # должен показать IP exit-ноды
```

### Полезные опции deploy-chain.sh

```
--entry USER@HOST        SSH-таргет entry (обязательно)
--exit  USER@HOST        SSH-таргет exit (обязательно)
--entry-endpoint HOST    публичный IP/домен entry (попадает в клиентский конфиг)
--exit-endpoint  HOST    публичный IP/домен exit (entry подключается к нему)
--client-name NAME       имя первого клиентского профиля (по умолчанию client1)
--client-port PORT       UDP-порт на entry для клиентов (по умолчанию 443)
--exit-port PORT         UDP-порт на exit для entry (по умолчанию 51820)
--mtu VALUE              MTU всех интерфейсов и клиента (по умолчанию 1280)
--dns "IP, IP"           DNS в клиентском профиле (по умолчанию "1.1.1.1, 1.0.0.1")
--out DIR                куда сохранить клиентский конфиг (по умолчанию ./out)
--skip-install           не устанавливать AmneziaWG (только переконфигурировать)
--userspace              установить amneziawg-go вместо kernel module
--kernel                 требовать kernel module, без fallback
--force-install          переустановить AmneziaWG даже если версия совпадает
--ssh-opts "OPTS"        доп. опции ssh/scp, например "-p 2222"
```

Переменные окружения с теми же именами (`ENTRY_TARGET`, `EXIT_TARGET`, ...) также
поддерживаются.

## Только входная нода + готовый ключ exit

Если `exit` уже настроен отдельно (AmneziaVPN/AmneziaWG или другой сервер) и у вас
есть его клиентский `.conf`, входную ноду можно поднять отдельно — exit трогать не нужно:

```bash
./deploy/deploy-entry-only.sh \
  --entry root@ENTRY_IP \
  --exit-config /path/to/exit-client.conf \
  --entry-endpoint vpn.example.com \
  --client-name laptop
```

Скрипт делает только на entry:

- берёт из `exit-client.conf` `PrivateKey`, `Address`, `[Peer]` (`PublicKey`,
  `PresharedKey`, `Endpoint`) и **все параметры обфускации AS IS** — это становится
  интерфейсом `awg1`;
- убирает/заменяет клиентские поля (`DNS`, `MTU`, `Table`, `PostUp`, `ListenPort`),
  ставит `Table = off`, `AllowedIPs = 0.0.0.0/0`, `PersistentKeepalive = 25`;
- создаёт `awg0` для ваших клиентов с новыми ключами и параметрами AWG 3.1;
- маршрутизирует трафик клиентов в `awg1` через policy routing (таблица 100) и
  делает **SNAT в IPv4-адрес из `Address`** (например, `10.8.0.2`). Поэтому exit
  видит трафик как от обычного клиента этого конфига и не требует правок;
- генерирует клиентский профиль с `Endpoint = vpn.example.com:443`.

Требования к `--exit-config`:
- обычный текстовый AmneziaWG-конфиг с одним `[Peer]` (не QR/`vpn://`/JSON —
  сначала экспортируйте или декодируйте его в `.conf`);
- желательно `AllowedIPs = 0.0.0.0/0`; если там другое значение, скрипт
  предупредит и принудительно поставит `0.0.0.0/0`;
- нужен IPv4-адрес в `Address` (используется для SNAT).

Важно: не используйте этот же ключ/конфиг одновременно на entry и ещё на одном
устройстве. Для WireGuard это один и тот же peer: при подключении с двух сторон
он будет «переезжать» между endpoint'ами и ломать сессии. Если exit — ваш сервер,
заведите для entry отдельного peer.

Остальные опции (`--client-port`, `--mtu`, `--dns`, `--out`, `--skip-install`,
`--userspace`, `--kernel`, `--force-install`, `--ssh-opts`) такие же, как у
`deploy/deploy-chain.sh`.

## Добавление новых клиентов (несколько устройств)

Один клиентский профиль создаётся при первичной установке (`deploy-chain.sh` или
`deploy-entry-only.sh`). Для каждого нового устройства добавьте отдельного клиента:

```bash
./deploy/add-client.sh \
  --entry root@ENTRY_IP \
  --name phone \
  --template ./out/client1.conf
```

`--template` необязателен, но удобен: из существующего профиля берутся `Endpoint`
(хост и порт), `DNS` и `MTU`. Без него укажите домен/порт явно:

```bash
./deploy/add-client.sh \
  --entry root@ENTRY_IP \
  --name work-laptop \
  --entry-endpoint files.antimind.xyz
```

Что делает скрипт:

- читает `/etc/amnezia/amneziawg/awg0.conf` на entry и берёт оттуда общие параметры
  AWG 3.1 (`S1–S4`, `H1–H4`, `HeaderProtectionKey`, `RandomTrailers`, `DisableCookies`);
- выбирает следующий свободный адрес в `10.65.65.0/24` (обычно `.3`, `.4`, ...);
- генерирует новую пару ключей, PSK и клиентские параметры (`Jc/Jmin/Jmax`,
  тайминги, `I1/I2`);
- добавляет `[Peer]` в `awg0.conf` на entry, делает `.bak` и применяет изменения
  через `awg syncconf` — **без перезапуска и без разрыва уже подключённых клиентов**;
- сохраняет новый профиль в `./out/<name>.conf` (права 600).

Если файл `./out/<name>.conf` уже существует, скрипт откажется его перезаписывать;
используйте другое `--name` или `--force` (при `--force` старый peer на сервере
останется, так что лучше просто выбрать новое имя).

Каждому устройству — **отдельный** профиль. Не копируйте один `.conf` на несколько
устройств: для WireGuard/AmneziaWG это один и тот же peer, и подключения будут
мешать друг другу.

## Импорт конфигов в AmneziaVPN

AmneziaVPN (актуальная версия 5.x, для AWG 3.1 нужна 5.0.2.1+) умеет импортировать
обычный `.conf` как стороннее AmneziaWG-подключение:

1. Передайте `./out/<name>.conf` на устройство (`.conf` содержит приватный ключ —
   используйте защищённый канал и не публикуйте файл).
2. Откройте AmneziaVPN → `+` (или `Get Started`, если подключений ещё нет) →
   **Connection settings file** (в русской локализации — файл с настройками
   подключения / импорт из файла).
3. Выберите `.conf` → `Continue` → `Connect`.

Приложение распознаёт конфиг как AmneziaWG по наличию ключей `Jc`, `S1`, `H1`,
`HeaderProtectionKey` и т.д. Для корректного импорта DNS в AmneziaVPN в строке
`DNS` должно быть **два IPv4-адреса** (по умолчанию `1.1.1.1, 1.0.0.1` — так и есть;
если меняете `--dns`, оставляйте два IP).

Также можно использовать QR-код (если установлен `qrencode`):

```bash
qrencode -o out/phone.png < out/phone.conf
# или показать в терминале:
qrencode -t ansiutf8 < out/phone.conf
```

В AmneziaVPN выберите `+` → **QR code** и отсканируйте. Импорт файлом надёжнее для
больших конфигов; QR удобен для телефона.

Если AmneziaVPN пишет, что протокол/конфиг не поддерживается — обновите приложение
до последней версии 5.x (старые версии не знают параметров AWG 3.1). После импорта
проверьте, что подключение поднимается и `curl -4 ifconfig.me` показывает IP exit-ноды.

## Доступ к входной ноде по домену

AmneziaWG не использует TLS/SNI: домен нужен только для resolve `Endpoint` в
клиентском конфиге. В обоих скриптах достаточно передать домен в `--entry-endpoint`:

```bash
# полная схема
./deploy/deploy-chain.sh \
  --entry root@ENTRY_IP --exit root@EXIT_IP \
  --entry-endpoint vpn.example.com \
  --exit-endpoint  exit.example.com

# только entry
./deploy/deploy-entry-only.sh \
  --entry root@ENTRY_IP --exit-config exit-client.conf \
  --entry-endpoint vpn.example.com
```

Что нужно со стороны DNS/домена:

1. **A-запись** `vpn.example.com` → публичный IPv4 entry. Используйте
   DNS-only/непроксируемую запись: если домен на Cloudflare — включите «DNS only»
   (серая тучка), прокси Cloudflare не пропускает UDP/WireGuard.
2. Не добавляйте AAAA-запись, если у entry нет IPv6: клиент может выбрать IPv6 и
   подключение не состоится. Схема туннелирует только IPv4.
3. Домен не должен быть в блок-листах РКН/ТСПУ и не должен блокироваться у
   оператора. Он не обязан быть «свежим» или с TLS-сертификатом — сертификат для
   AmneziaWG не нужен.
4. TCP-сервисы на том же домене/порту (HTTPS 443/TCP) не конфликтуют:
   AmneziaWG слушает UDP/443. В firewall/security group должен быть открыт
   **UDP/443**.
5. TTL для A-записи лучше небольшой (60–300 с). При смене IP entry обновите
   A-запись и переподключите клиентов: `awg-quick` резолвит `Endpoint` при
   запуске интерфейса/переподключении, уже поднятый тоннель сам DNS перечитывать
   не будет. На мобильных/desktop-клиентах обычно достаточно переподключиться
   (toggle VPN / перезапуск профиля).
6. Для exit в `deploy/deploy-chain.sh` домен работает так же (`--exit-endpoint`).
   Если DNS exit-домена изменился на лету, на entry помогут
   `systemctl restart awg-quick@awg1` (или `awg set awg1 peer ... endpoint ...`).

## Установка AmneziaWG отдельно на ноду

```bash
scp deploy/install-amneziawg.sh root@HOST:/root/
ssh root@HOST 'bash /root/install-amneziawg.sh'
```

По умолчанию скрипт пытается собрать kernel module через DKMS, а при неудаче
(нет headers, неподдерживаемое ядро, Secure Boot, OpenVZ/LXC) автоматически
переходит на userspace `amneziawg-go`. Принудительно:

```bash
bash install-amneziawg.sh --kernel      # только kernel module
bash install-amneziawg.sh --userspace   # только amneziawg-go
bash install-amneziawg.sh --force       # переустановить
```

Userspace-режиму нужен доступный `/dev/net/tun` на VPS.

### После обновления ядра / ребута

Kernel-модуль AmneziaWG собирается через DKMS под конкретное ядро. Если VPS
обновил ядро (например, через `unattended-upgrades`) и перезагрузился в новое
ядро, для которого нет `linux-headers`, модуль может не собраться/не загрузиться.
Внешне это выглядит так: после ребута клиенты перестают подключаться, а
`awg-quick@awg0`/`awg-quick@awg1` находятся в статусе `failed`.

Проверить причину на ноде:

```bash
uname -r
dkms status
modinfo amneziawg | grep -E '^(filename|version):' || true
lsmod | grep amneziawg || true
journalctl -b -u awg-quick@awg0 -u awg-quick@awg1 --no-pager -n 100
```

Признаки проблемы в логах:
- `Error: Unknown device type.`
- `Missing WireGuard (Amnezia VPN) kernel module. Falling back...`
- `amneziawg-go: command not found`

Быстрое исправление на entry/exit (Ubuntu/Debian):

```bash
apt-get update
apt-get install -y "linux-headers-$(uname -r)"
dkms autoinstall
modprobe amneziawg

# на entry:
systemctl restart awg-quick@awg1
systemctl restart awg-quick@awg0

# на exit:
systemctl restart awg-quick@awg0
```

Либо просто пересобрать установщиком:

```bash
sudo bash install-amneziawg.sh --force
```

Если headers для текущего ядра недоступны (или не хотите зависеть от обновлений
ядра) — переключитесь на userspace-режим:

```bash
sudo bash install-amneziawg.sh --force --userspace
```

Проверка после исправления:

```bash
awg show awg1 latest-handshakes   # на entry: должен быть ненулевой handshake с exit
awg show awg0                      # на entry/exit: handshake клиентов/entry
systemctl is-active awg-quick@awg0 awg-quick@awg1
```

Чтобы не ловить это после каждого обновления ядра, ставьте мета-пакет с headers
для вашего дистрибутива (`linux-headers-generic` / `linux-headers-virtual` в
Ubuntu, `linux-headers-amd64` в Debian) и после обновления ядра проверяйте
`dkms status` до перезагрузки. Альтернатива — изначально ставить AmneziaWG в
userspace-режиме (`--userspace`): он не зависит от версии ядра, но требует
`/dev/net/tun`.

## Что создаётся на серверах

### exit (`/etc/amnezia/amneziawg/awg0.conf`)

- адрес тоннеля `10.66.66.1/24`, `ListenPort` = `--exit-port` (51820);
- peer — entry (`10.66.66.2/32`);
- `ip_forward=1`, NAT `MASQUERADE` в внешний интерфейс, TCPMSS clamp;
- systemd: `awg-quick@awg0` (enabled).

### entry

- `/etc/amnezia/amneziawg/awg0.conf` — сервер для клиентов:
  `10.65.65.1/24`, `ListenPort` = `--client-port` (443), peer клиента `10.65.65.2/32`;
- `/etc/amnezia/amneziawg/awg1.conf` — uplink-клиент до exit:
  `10.66.66.2/32`, `Table = off`, `Endpoint = EXIT:51820`, `AllowedIPs = 0.0.0.0/0`;
- policy routing: `ip rule from 10.65.65.0/24 table 100`, `default dev awg1 table 100`;
- NAT: `MASQUERADE` трафика `10.65.65.0/24` в `awg1` (источник для exit — `10.66.66.2`);
- `ip_forward=1`, FORWARD-правила, TCPMSS clamp;
- systemd: `awg-quick@awg0` и `awg-quick@awg1` (enabled).

Общий файл `/etc/sysctl.d/99-amneziawg-chain.conf` включает `net.ipv4.ip_forward = 1`.

## Проверка и диагностика

```bash
# на entry
ssh root@ENTRY_IP 'awg show; systemctl status awg-quick@awg0 awg-quick@awg1 --no-pager'

# на exit
ssh root@EXIT_IP 'awg show; systemctl status awg-quick@awg0 --no-pager'

# логи при ошибке запуска
ssh root@ENTRY_IP 'journalctl -u awg-quick@awg0 -u awg-quick@awg1 -n 100 --no-pager'
ssh root@EXIT_IP  'journalctl -u awg-quick@awg0 -n 100 --no-pager'
```

Признаки рабочей схемы:

- на entry `awg show awg1` показывает ненулевой `latest handshake` с exit;
- после подключения клиента на entry `awg show awg0` показывает handshake и растущий transfer;
- `curl -4 ifconfig.me` с клиента возвращает IP exit-ноды.

Если handshake не появляется:

1. Проверьте, что облачный firewall/security group пропускает UDP-порты.
2. Проверьте время на VPS (`timedatectl`): рассинхронизация часов ломает handshake WireGuard.
3. Проверьте, что entry реально видит `EXIT_ENDPOINT:EXIT_PORT` (`nc -u -vz` или `tcpdump -ni any udp port 51820`).
4. Если VPS за NAT, укажите реальные публичные `--entry-endpoint`/`--exit-endpoint`.

Проблемы с MTU (сайты открываются, но большие страницы/загрузки зависают):

```bash
./deploy/deploy-chain.sh ... --mtu 1240
```

(схема уже включает TCPMSS clamp, но при нестандартном канале может помочь меньший MTU).

## Ограничения и важные нюансы

- **Entry видит расшифрованный трафик клиента**: это IP-роутер между двумя
  WireGuard-тоннелями. Используйте только свои/доверенные entry-ноды. Если entry
  не доверенный, нужна другая схема (например, VLESS/REALITY-чейнинг с end-to-end
  шифрованием до exit).
- Клиентский профиль содержит `AllowedIPs = 0.0.0.0/0, ::/0`. IPv6 через схему не
  маршрутизируется (пакеты будут отбрасываться внутри тоннеля — утечки IPv6 нет),
  но и IPv6-доступа не будет. При необходимости настройте IPv6 отдельно.
- Повторный запуск `deploy/deploy-chain.sh` генерирует новые ключи и параметры и
  перезаписывает конфиги на нодах — ранее выданные клиентские профили перестанут
  работать. Сохраняйте старые `out/*.conf` или делайте резервные копии конфигов.
- Скрипт создаёт один клиентский профиль за запуск. Для второго устройства нужно
  добавить ещё один `[Peer]` в `/etc/amnezia/amneziawg/awg0.conf` на entry
  (`AllowedIPs = 10.65.65.3/32`, свои ключи/PSK) и выдать ему конфиг с теми же
  параметрами `leg1`, либо расширить скрипт под список клиентов.
- В РФ организация/реклама средств обхода и размещение VPN-сервисов регулируются
  законодательством; используйте инфраструктуру и решения на свой риск.

## Файлы

- `deploy/install-amneziawg.sh` — установка AmneziaWG 3.1 на ноду.
- `deploy/deploy-chain.sh` — развёртывание связки entry+exit и генерация профиля клиента.
- `deploy/deploy-entry-only.sh` — настройка только entry с готовым ключом/конфигом exit.
- `deploy/add-client.sh` — добавление нового клиента на entry без пересоздания цепочки.
- `README.md` — эта инструкция.
