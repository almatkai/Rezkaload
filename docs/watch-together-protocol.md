# Совместный просмотр Mac ↔ Windows: протокол v1

Основа ветки: `feat/windows-app` по явному согласованию пользователя. Один сервер WebSocket держит комнаты в памяти; видео, файлы, cookies и CDN-токены через него не передаются. Размещение/WSS-домен отдельно согласуются после локальной приёмки. Публичный сервер пока не задан: UI честно просит адрес сервера, без фиктивного рабочего URL.

## Пользовательский сценарий и интерфейс

На обоих устройствах — «Смотреть вместе». В Mac кнопка/команда доступна и до открытия фильма, открывает окно плеера и простую sheet. В Windows доступна в главном окне и плеере. Одна активная комната на приложение. Диалог: адрес WSS-сервера, имя (не аккаунт), «Создать комнату» или код + «Подключиться». Последние сервер/имя сохраняются; коды и токены — только в памяти. После входа: код и «Скопировать», имена/состояние двух участников, текущий фильм, статус соединения, «Выйти», у создателя «Показать текущее видео обоим» и «Закрыть комнату». Оба могут управлять паузой/позицией/скоростью. Выбор другого видео — только создатель. Громкость/субтитры индивидуальны. Без градиентов, glass, декоративных бейджей/полос и выдуманного чата/видеозвонков.

Комната может создаваться пустой. Создатель открывает фильм и явно отправляет его в комнату. У гостя автоматически открывается та же карточка/серия/озвучка через собственный CinemarProvider. Пока источник не готов или у участника буферизация, общий просмотр стоит на паузе. Не скрывать ошибку источника: она остаётся видна, участник — «Не готов». При смене видео старые async-результаты и команды по старой epoch отбрасываются.

Локальные файлы: создатель отправляет только название, длительность и sampled fingerprint; гость выбирает свой файл и клиент подтверждает fingerprint/длительность до ready. Сам файл и абсолютный путь не передаются. Fingerprint = SHA256 от UTF-8 строки `rezkaload-local-v1:<size>:` + первые min(1MiB,size) байт + min(1MiB,size) байт с позиции floor(max(0,size-1MiB)/2) + последние min(1MiB,size) байт. Даже маленькие файлы дают три части (повторяющиеся байты допустимы). Это проверка совпадения выборок, не полная проверка целостности. Временные сетевые `.m3u8` URL не разрешены как общедоступный media descriptor; для них UI просит открыть карточку либо одинаковые локальные файлы.

## Транспорт и сообщения

WSS для любых внешних адресов. `ws://localhost`, `ws://127.0.0.1`, `ws://[::1]` разрешены только для локальной разработки. URL без credentials, query/fragment, путь `/ws`. JSON UTF-8, каждое сообщение содержит `v:1` и `type`. Максимальный payload 16 KiB. Нет токенов в URL или логах. Клиенты соединяются из native/main, не из renderer.

`create {name}` / `join {code,name}` → `welcome {code,participantId,resumeToken,isHost,serverTime,epoch,media,state,peers}`. Код комнаты — случайные 12 символов Crockford Base32 (`0123456789ABCDEFGHJKMNPQRSTVWXYZ`), отображение `XXXX-XXXX-XXXX`; join принимает без дефисов/регистр игнорируется. resumeToken — 32 случайных байта base64url, возвращается только своему участнику. В комнате максимум два участника. `resume {code,participantId,resumeToken}` возвращает новый welcome; чужой токен/ID отклоняется.

`snapshot {code,serverTime,epoch,barrier,media,state,peers}` — актуальное состояние, без resumeToken. Welcome тоже включает barrier. `state={revision,paused,position,rate,at,reason}`; position в секундах, at — серверное Unix время в миллисекундах (сервер использует стабильную шкалу: wall-clock при старте + monotonic elapsed). Когда paused=false, позиция на момент t: `position + max(0,t-at)/1000*rate`; до будущего at воспроизведение не запускается. `peers=[{id,name,isHost,connected,ready,buffering,duration?}]`. Поле reason — короткий протокольный код: `empty|media|waiting|play|pause|seek|rate|buffering|disconnect|joined|ready`.

`ping {t0}` → `pong {t0,serverTime}` для смещения часов по midpoint/RTT. Клиент хранит небольшой набор последних замеров, предпочитает минимальный RTT. Клиенты обновляют clock каждую 2 с; сервер рассылает snapshot каждую 1 с во время playback и каждую 5 с на паузе. WebSocket ping/pong контролирует живость транспорта.

`media {descriptor}` — только создатель. Меняет epoch, сбрасывает ready обоих, ставит паузу на 0 и rate=1. Descriptor:

- `{kind:'catalog',pageURL,title,year,folderTitles,voiceTitle,qualityHeight}`. Только HTTP(S) карточка, без credentials/query/fragment и без `.m3u8`; можно удалить query/fragment на клиенте до отправки. Не включать embed/CDN URL, opaque data, cookies, poster URL. Названия папок и озвучки разрешаются заново у каждого участника; высота — предпочтение с обычным fallback.
- `{kind:'local',title,duration,fingerprint}`. fingerprint — 64 lowercase hex. Путь/файл не включаются.

`ready {epoch,barrier,ready,buffering,duration?}` сообщает готовность текущего media/барьера. barrier увеличивается при media, seek, join/rejoin, disconnect и первом уходе в buffering; сервер сбрасывает ready обоих. Поздний ready со старым barrier не может разрешить воспроизведение после новой перемотки. Новая seek создаёт общую паузу на цели с сохранением намерения играть; оба seek-ят, затем ready для нового barrier, затем scheduled play. Гость для local отправляет ready только после совпадения fingerprint и длительности (допуск 0.5 с); catalog при различии длительностей >2 с показывает предупреждение и остаётся not-ready. Сервер дополнительно проверяет длительности, не запускает при отсутствии обоих участников/ready или при buffering.

`control {epoch,revision,action,position?,rate?}`; action `play|pause|seek|rate`. Оба участника имеют право управлять комнатой. Команды применяются в порядке получения (last-writer-wins), независимо от revision. Поле revision обязательно для совместимости и содержит последнюю полученную state revision. При несовпадении epoch любая команда, включая pause, получает свежий snapshot и `error {code:'stale',message}`. Seek принимает позицию ≥0, не выше известной общей длительности. Rate от 0.5 до 2. Play/seek/rate планируются с at=serverNow+400ms при воспроизведении; pause применяется немедленно. Не использовать локальное currentTime как новый seek при обычном play/pause.

При буферизации сервер сохраняет желание продолжить, но ставит общую паузу. Когда оба ready и connected — планирует продолжение с той же позиции. Явная pause отменяет это намерение. Disconnect ставит паузу и отменяет автоматическое продолжение; после reconnect пользователь снова нажимает play. Play при неготовом или буферизующем участнике сохраняет желание продолжить без ошибки, оставляет paused=true с reason=waiting и автоматически запускает воспроизведение, когда оба готовы. Повторный play в том же состоянии ожидания не меняет revision и не рассылает snapshot. Явная pause всегда рассылает snapshot с reason=pause, даже во время ожидания.

`leave {}` удаляет свою reservation и закрывает сокет; `close {}` только создатель закрывает всю комнату; сервер шлёт `closed {reason}`. Host disconnect не передаёт права гостю. Reservation после обрыва живёт 60 с; комната без создателя после grace закрывается. Пустые комнаты очищаются. Resume максимум 5 попыток с backoff+jitter, состояние UI «Связь потеряна» и локальная пауза; leave/close отменяют retries. Перезапуск сервера теряет комнаты — честный not_found и предложение создать новую, без бесконечных повторов.

Ошибки: `error {code,message}`; коды `bad_message|not_found|full|forbidden|stale|not_ready|rate_limited|capacity|mismatch`. Они не содержат media URLs/токенов/имен файлов из запроса.

## Правила клиентов

Все доступные transport controls должны синхронизироваться. В room-mode Mac скрывает стандартные AVKit transport controls и показывает доступные с клавиатуры room play/pause/seek/rate, направленные в controller; в solo AVKit остаётся прежним. FloatingPlayer использует те же callbacks в room-mode. Это предотвращает неоднозначность KVO: buffering, remote apply и пользовательские действия не смешиваются. Windows button/slider/keyboard направляются через один room-aware transport adapter. На время async seek/планового старта действует generation/revision-tagged applyingRemote target до завершения async-событий; background buffering не трактуется как намеренная pause. Перемотка во время paused обновляет общий timeline. Correction: >0.8 с — seek; 0.12–0.8 с при playback — краткая скорость ±3% от общей, затем восстановление; <0.12 с не трогать. Громкость/субтитры не отправлять. Новая epoch всегда сбрасывает pending resume и старые playback tasks.

Два клиента применяют только revision ≥ последней для той же epoch; snapshot peer-status без новой revision не создаёт command. Для Mac использовать публичные методы/состояние PlayerViewModel и AVPlayer observers, cleanup observers/timers при leave/deinit. Для Windows — единственный app-level main WatchSession, ограниченные IPC, renderer получает только собственное безопасное состояние, не resumeToken; смена активного player отвязывает старый. Конструктор endpoint отдельно валидирует WSS/loopback для обоих клиентов.

## Сервер и приёмка

`watch-server/`: Node≥22.12, ws 8.23.1, createWatchServer({host:'127.0.0.1',port:0,...}) для тестов; CLI HOST/PORT для размещения. `/healthz` без PII, `/metrics` агрегаты. Один процесс/реплика, комнаты в памяти, нет БД/Redis/Docker/публичных ресурсов до отдельного разрешения. Ограничения: MAX_ROOMS=100 (admission product limit, не оценка RAM), MAX_CONNECTIONS=400, 2 peers/room, 10 msg/s с burst20, auth deadline10s, max buffered send64KiB, maxAge12h. Reject provided Origin по умолчанию (native/main не шлют Origin), allowlist через конфиг при необходимости; не доверять X-Forwarded-For без явно заданного trusted proxy. Graceful shutdown закрывает сокеты и таймеры. Без логов payload/codes/tokens.

Тесты: два реальных WS-клиента create/join, host-only media, общая pause/play/seek/rate, readiness и buffering, clock/revision/epoch, disconnect/rejoin, invalid token/room/full, большой payload/rate-limit/backpressure/TTL/shutdown, 2× ожидаемого тестового пика с замером RSS. Оба app-клиента получают одинаковый JSON fixture v1; pure timeline/validation tests на Swift и JS; Electron smoke с настоящим fixture-HLS и двумя sessions, Mac compile+player harness. Все сетевые listening-тесты только loopback port0 после network-change-safety; никакого изменения Docker/маршрутов/firewall. Для реального Mac↔Windows извне потребуются WSS-хост и отдельное одобрение размещения.

## Прямое подключение через Tailscale (v1, решение пользователя 2026-12-09)

Пользователь выбрал прямое соединение без внешнего сервера: комнату держит сам Mac, Windows-участник подключается к нему по Tailscale (WireGuard-туннель, NAT traversal и шифрование делает Tailscale). Node `watch-server/` остаётся опцией для будущего WSS-хоста, но основной сценарий — встроенный хост на Mac. Wire-протокол v1 не меняется: встроенный хост обязан вести себя как `watch-server/server.js` (те же сообщения, барьеры, лимиты, коды ошибок).

Встроенный хост Mac (Network.framework, `NWListener` + `NWProtocolWebSocket`):

- Запускается только по кнопке «Создать комнату на этом Mac» и только пока комната жива; leave/close/выход из приложения останавливают listener и все сокеты.
- Слушает ТОЛЬКО Tailscale IPv4-адрес этого Mac (100.64.0.0/10, найден через getifaddrs на utun-интерфейсе) через `requiredLocalEndpoint`. Никогда 0.0.0.0/::/LAN-адрес. Нет Tailscale-адреса → ошибка «Включите Tailscale на этом Mac» и хост не стартует. Исчез адрес/интерфейс → комната закрывается с понятной ошибкой.
- Порт по умолчанию 47631; если занят — следующие до 47640; иначе ошибка.
- Одна комната, 2 участника, те же лимиты payload/скорости сообщений/auth deadline/backpressure, отказ при наличии Origin, без логов payload/кодов/токенов. Healthz/metrics не нужны.
- Mac-клиент создателя подключается к своему хосту тем же WebSocket-клиентом по `ws://<tailscale-ip>:<port>/ws` (как любой участник).
- Часы: стабильная шкала хоста (wall-clock при старте + monotonic elapsed), как в Node.

Адреса (оба клиента, общие fixtures `endpoints`): `ws://` теперь разрешён для loopback и для Tailscale-адресов — IPv4 100.64.0.0/10 (100.64.0.0–100.127.255.255), IPv6 fd7a:115c:a1e0::/48 и имён `*.ts.net`. Остальное — только `wss://`. Ввод без схемы: Tailscale/loopback хост → `ws://`, иначе `wss://`. Путь всегда нормализуется в `/ws`, без credentials/query/fragment.

Приглашение: хост показывает адрес `100.x.y.z:port` и код `XXXX-XXXX-XXXX`; «Скопировать приглашение» копирует одну строку `<host:port> <XXXX-XXXX-XXXX>`. Поле адреса в диалоге подключения (Mac и Windows) принимает вставленное приглашение целиком: адрес и код разбираются автоматически (общие fixtures `invites`). Код комнаты по-прежнему обязателен — Tailscale ограничивает круг устройств, код — доступ к комнате.

UI: у создателя на Mac — «Создать комнату на этом Mac (Tailscale)», адрес+код, «Скопировать приглашение», короткая подсказка «Второй участник должен быть в вашей сети Tailscale». На Windows — поле «Приглашение или адрес», «Подключиться». Если подключение не удаётся по Tailscale-адресу — сообщение «Не удаётся подключиться. Проверьте, что Tailscale включён на обоих компьютерах и вы в одной сети».
