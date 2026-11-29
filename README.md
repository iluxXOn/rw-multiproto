# rw-multiproto — мультипротокольная нода Remnawave поверх eGames

Скрипт для **чистой ноды**, уже установленной скриптом eGames
(`remnawave-reverse-proxy` → установка ноды, вариант **Nginx**) и подключённой к панели.
Он поднимает 4 транспорта, собирает конфиг-профиль для панели и печатает настройки хостов.

Проверено на: Remnawave panel 3.4.x, remnawave/node 3.4.6 (Xray v26.11.9), раскладка eGames
`/opt/remnanode` (nginx в Docker на `unix:/dev/shm/nginx.sock`, сертификаты в `/etc/letsencrypt/live`).

## Что получается на ноде

| # | Хост | Порт | Для чего |
|---|------|------|----------|
| 1 | VLESS + REALITY + Vision | TCP 443 | Основной. Домашний интернет, максимальная скорость |
| 2 | VLESS + XHTTP + REALITY + VLESS Encryption + Vision | TCP 8443 | Мобильный интернет. XHTTP держит мало TLS-соединений и редко провоцирует «лимит рукопожатий» |
| 3 | Hysteria2 (опционально salamander) | UDP 443 | Быстрый UDP там, где его не режут. Для сканера выглядит как HTTP/3 твоего сайта |
| 4 | VLESS + XHTTP через CDN + VLESS Encryption | TCP 443 (CDN) | Запасной, опционально. Работает даже при блокировке IP ноды |

Все REALITY-инбаунды используют self-steal от eGames: сканер видит настоящий сайт с настоящим
сертификатом твоего домена. Это касается TCP 443 и 8443, а через Hysteria2 и HTTP/3 на UDP 443.
Порт 80 отдаёт редирект на HTTPS, как у обычного сайта.

## Что скрипт меняет в системе

- `/opt/remnanode/docker-compose.override.yml`. Монтирует `/etc/letsencrypt` и `/var/www/html`
  в `remnanode`. Сам `docker-compose.yml` от eGames **не трогается**.
- `/opt/remnanode/nginx.conf`. Дописывает в конец **управляемый блок**: сервер на :80 и, если указан
  CDN, server для CDN-домена. Перед записью делает бэкап, проверяет `nginx -t` и при ошибке
  откатывает изменения.
- ufw: открывает `443/udp`, `8443/tcp`, `80/tcp`. Правило 2222 только для IP панели остаётся от eGames.
- `/etc/sysctl.d/99-rw-multiproto.conf`: BBR и буферы UDP для QUIC.
- `/etc/letsencrypt/renewal-hooks/deploy/90-rw-multiproto-restart-node.sh`. После продления
  сертификата перезапускает ноду, потому что Hysteria2 читает сертификат при старте.
- `/opt/remnanode/multiproto/`: ключи (`secrets.env`), профиль (`profile.json`), подсказки
  (`hosts.txt`), бэкапы. Права 600/700.

Ключи генерирует **Xray из контейнера ноды** (`xray x25519`, `xray vlessenc`). Профиль перед выдачей
проверяется тем же ядром: `xray run -test`.

## Использование

```bash
# скопировать на ноду и запустить
scp rw-multiproto.sh root@NODE:/root/
ssh root@NODE

bash rw-multiproto.sh                          # 3 хоста: Vision, XHTTP-REALITY, Hysteria2
bash rw-multiproto.sh --cdn-domain cdn.example.com   # + XHTTP через CDN
bash rw-multiproto.sh --hy2-obfs salamander    # Hysteria2 с обфускацией salamander
bash rw-multiproto.sh --render-only            # только собрать профиль, систему не менять
bash rw-multiproto.sh --rollback               # откатить изменения
bash rw-multiproto.sh --help
```

Повторный запуск идемпотентен: ключи и пути сохраняются, и клиентские ссылки не ломаются.
С `--regen` всё генерируется заново, и пользователям придётся обновить подписку.

## Что сделать в панели

1. **Конфиг-профили → Создать**. Вставь `/opt/remnanode/multiproto/profile.json` (на каждую ноду
   свой профиль: у каждой свой домен и свои ключи). Пример структуры лежит в `profile.example.json`.
2. **Ноды → нода → Конфиг-профиль**: выбери новый профиль и включи нужные инбаунды.
3. **Хосты**: создай хосты по выводу скрипта (`hosts.txt`). Коротко:
   - адрес — self-steal домен ноды (для CDN-хоста — CDN-домен);
   - **Fingerprint: `firefox`**. В отчётах осени 2026 говорится, что ТСПУ стал выделять стандартный
     `chrome` из Xray. Это данные одного источника. Если `chrome` у тебя работает, не меняй его, и
     **никогда не меняй fingerprint во время «фриза»**;
   - XHTTP-хостам в **XHTTP extra params** вставь `xmux` из вывода скрипта;
   - CDN-хосту выставь **Security layer: TLS**, SNI и Host равные CDN-домену.

Remnawave сам:
- выводит клиентский `encryption` из серверного `decryption` (VLESS Encryption),
- берёт `flow: xtls-rprx-vision` из инбаунда,
- передаёт клиентам `finalmask` (salamander) Hysteria2, в том числе в форматах Mihomo и sing-box.

Клиенты с XHTTP + Encryption требуют свежего ядра: Happ, v2rayN или Hiddify последних версий.
Хост 1 (Vision) остаётся для старых клиентов.

## CDN (хост 4): как это работает

```
клиент ──TLS(SNI=cdn.example.com)──► CDN ──HTTPS(SNI=cdn.example.com)──► нода:443
   REALITY видит «чужой» SNI → отдаёт в nginx → location /<путь> → Xray XHTTP на 127.0.0.1
```

- В CDN заведи домен с origin = IP ноды и HTTPS на порт 443.
- Сертификат eGames обычно выпущен на self-steal домен. Если он не покрывает CDN-домен, в CDN
  ставь режим SSL «Full», не strict, либо выпусти wildcard (eGames умеет DNS-01).
- Режим `packet-up` (по умолчанию) совместим с любым CDN. `stream-up` быстрее, но требует
  поддержки gRPC/HTTP2 к origin.
- Cloudflare из РФ сам по себе часто душится. Для мобильных «белых списков» CDN поможет, только если
  он сам в белом списке.

## Рекомендации

То, что настройкой ноды не решить.

**Хостинг.** «Заморозка» TCP после ~15–20 КБ (≈25 пакетов) действует на соединения к IP
зарубежных дата-центров из «подозрительных» ASN. Замечена с июня 2025, по TCP и UDP, сильнее
всего на мобильных операторах. По отчётам, в блок-листах **Hetzner, DigitalOcean, OVH, Vultr,
Contabo, Scaleway**. Бери менее массовых хостеров и проверяй IP до покупки или сразу после.
Помогает [hyperion-cs/dpi-checkers](https://github.com/hyperion-cs/dpi-checkers) (тест «TCP 16-20»).
Этот фриз не обходится ни транспортом, ни фрагментацией: цензор считает байты по всему соединению.

**Мобильные «белые списки».** На мобильном интернете действует режим «запрещено всё, кроме списка»
по подсетям назначения. Его обходит только **relay внутри РФ** на IP из белого списка
(Yandex Cloud, VK Cloud и т.п.) с выходом на зарубежную ноду. Лучше простой TCP-форвард
(HAProxy/nginx stream/iptables): тогда REALITY остаётся сквозным, и российский VPS не видит
содержимого. Учти, что по отчётам с мая–июня 2026 часть российских облаков тоже попадает под
ограничения, так что это гонка.

**Профиль трафика.**
- Мало пользователей на один IP: семья и друзья, а не сотни. Больше пользователей — заметнее профиль.
- Несколько нод у разных хостеров и в разных странах, чтобы IP можно было быстро сменить.
- Не публикуй подписку и домены нод в открытых чатах.

**Клиенты.**
- Домашний интернет: хост 1 (Vision).
- Мобильный: хост 2 (XHTTP-REALITY).
- UDP режут: Hysteria2 не используй.
- Включи TUN и DNS через туннель (шаблон DNS для клиента — в предыдущем ответе), отключи IPv6.
- Российские сайты направляй мимо прокси: нода их всё равно блокирует, чтобы российские сервисы
  не видели её IP.

**Тестирование.**
- Проверяй каждый хост 2–3 минуты на своём операторе.
- Если словил фриз, подожди около 2 минут перед следующей попыткой: по отчётам, блок за
  «шквал рукопожатий» временный.

## Ограничения и непроверенное

- Скрипт рассчитан на вариант eGames **с Nginx**. Вариант с Caddy не поддерживается.
- Связку XHTTP + VLESS Encryption + Vision допускает документация Xray, и скрипт проверяет её
  через `xray run -test`. Сквозное подключение реальным клиентом на твоём операторе проверь сам.
- Port hopping для Hysteria2 не включён: формат `udpHop` в Remnawave (quicParams) и в новом Xray
  (маска `udphop`) сейчас расходится.
- Данные о методах ТСПУ взяты из открытых отчётов и частично не подтверждены независимо. Обстановка
  меняется понедельно.

## Источники

- net4people/bbs #490: «заморозка» 16–20 КБ, белые списки по SNI/CIDR — https://github.com/net4people/bbs/issues/490
- Сводный отчёт по РФ (октябрь 2026, один автор, уровни уверенности указаны) — https://gist.github.com/nothing-holding/b7f30332411dabbd151abe8184e591fd
- XHTTP: Beyond REALITY (режимы, xmux) — https://github.com/XTLS/Xray-core/discussions/4113
- XHTTP-CDN + REALITY Vision на одном VPS — https://github.com/XTLS/Xray-core/discussions/4232
- Документация Xray: FinalMask, Hysteria, VLESS Encryption — https://github.com/XTLS/Xray-docs-next
- Скрипт eGames — https://github.com/eGamesAPI/remnawave-reverse-proxy
- Исходники Remnawave (генерация подписок, flow, encryption) — https://github.com/remnawave/backend
