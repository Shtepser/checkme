# CheckMe — CD

## Схема CD

```text
push в master
      │
      ▼
Build and Test (успех)
  ├─ тесты сервера и клиента
  ├─ production-сборка server/checkme-all.jar и client/
  ├─ проверка JAR: Main-Class и оба JDBC-драйвера
  └─ артефакт релиза (только push в master)
      │
      ▼
Release
  ├─ забирает артефакт из Build and Test (код заново не собирается)
  └─ проверяет его и публикует GitHub Release
      │
      ▼
GitHub Release
  checkme-<tag>.tar.gz
  checkme-<tag>.tar.gz.sha256
      │
      ▼
systemd timer (02:00 Europe/Moscow)
      │
      ▼
checkme-deploy.service
      │
      ▼
checkme-deploy.sh
  GET /repos/.../releases/latest
  скачать архив и .sha256
  проверить sha256
  распаковать в новый каталог releases/<tag>[-<время>]
  переключить symlink current
  systemctl restart checkme
  health-check http://127.0.0.1:<web.port>/health (ожидается 2xx)
  при ошибке — вернуть предыдущий current или снять current,
  затем следующий запуск повторит деплой
      │
      ▼
checkme.service (API на web.port)
```

Релиз создаётся только после успешного `Build and Test` для push в `master`.
Pull request и другие ветки релизов не создают. Тег:
`release-YYYYMMDD-<первые 7 символов SHA>`. Сборка production-артефактов идёт
в job `production-artifacts`; `Release` не пересобирает код, а только забирает
артефакт конкретного запуска и публикует его. Это гарантирует, что на сервер
попадёт ровно то, что прошло тесты и проверку артефактов.

## Что деплоится

- Сервер: `server/checkme-all.jar` — shadow/fat JAR.
- Клиент: `client/index.html`, `main.bundle.js`, статика.
- `VERSION` — тег, SHA коммита и время сборки.
- Вне релиза: `app.properties`, базы данных, `solutions/` и `tasks/`. Релиз их не трогает.

## Файлы

В `deployment/cd`:

| Файл | Что это                           |
|---|-----------------------------------|
| `install.sh` | скрипт установки                  |
| `checkme-deploy.sh` | скачивание, развёртывание и откат релиза |
| `checkme-wait-db.sh` | ожидание готовности БД перед стартом приложения |
| `checkme.service` | systemd-юнит приложения           |
| `checkme-deploy.service` | oneshot-юнит запуска деплоя       |
| `checkme-deploy.timer` | таймер деплоя                     |
| `app.properties.example` | шаблон конфига приложения         |
| `deploy.env.example` | шаблон `/etc/checkme/deploy.env`  |
| `checkme.env.example` | шаблон JVM-опций                  |
| `tests/test-checkme-deploy.sh` | сценарные тесты deploy-скрипта |

## Подготовка один раз

1. **Workflow в `master`.** В репозитории должны быть
   `.github/workflows/build-app.yaml` (имя workflow `Build and Test`) и
   `.github/workflows/release.yaml` (имя workflow `Release`).

2. **Права GitHub Actions.** Settings → Actions → General → Workflow permissions
   → **Read and write permissions**. Без этого `gh release create` получит 403.

3. **Сборка сервера.** В `kotlinServer/build.gradle.kts` блок `ShadowJar` должен
   содержать полное слияние service-файлов, иначе в JAR не попадёт драйвер MariaDB:
   ```kotlin
   tasks.withType<ShadowJar> {
       mergeServiceFiles()

       manifest {
           attributes["Main-Class"] = "checkme.ServerKt"
       }

       archiveBaseName = "checkme"
       archiveClassifier = "all"
   }
   ```
   В блоке не должно быть `mergeServiceFiles { setPath(...) }` и `exclude(...)`
   для классов приложения. Проверка (её же выполняет CI):

   ```bash
   cd kotlinServer
   ./gradlew shadowJar -x test
   unzip -p build/libs/checkme-all.jar META-INF/services/java.sql.Driver
   ```

   Ожидаются `org.postgresql.Driver` и `org.mariadb.jdbc.Driver`, а также
   `checkme/ServerKt.class` в списке файлов JAR.

4. **Сборка клиента.** В `kotlinClient/webpack.config.d/webpack.js`:
   ```js
   if (config.devServer) {
       config.devServer.port = client_port;
   }
   ```

5. **Токен для сервера (только для приватного репозитория).**
   Он создаётся в настройках **личного аккаунта**, а не репозитория:
   аватар → Settings → Developer settings → Personal access tokens →
   Fine-grained tokens → Generate new token.

   - Repository access: только репозиторий CheckMe.
   - Permissions: **Contents: Read-only**.

   Токен нужен установщику и `checkme-deploy.sh`; он не передаётся в GitHub
   Actions.

## Установка на сервер

Нужны Linux с `systemd`, `root`/`sudo`, интернет и **PostgreSQL 18+** (Docker-образ
`postgres:18.1`): миграции проекта используют `uuidv7()`. MariaDB — 11.x.
Docker — только если Docker-режим БД. Необходимо скопировать **всю папку**
`deployment/cd` на сервер:

```bash
scp -r deployment/cd user@SERVER:/tmp/checkme-cd
```

Запуск:

```bash
sudo bash /tmp/checkme-cd/install.sh
```

Установщик спросит:

- каталог установки — по умолчанию `/opt/checkme` (при повторной установке
  подставляется путь из `/etc/checkme/deploy.env`); допустим любой безопасный
  абсолютный путь без пробелов (например `/srv/checkme`);
- репозиторий — `owner/repo` или ссылку GitHub;
- токен GitHub — для приватного репозитория (ввод скрыт);
- порт приложения — по умолчанию `9999`;
- время и часовой пояс деплоя — по умолчанию `02:00`, `Europe/Moscow`;
- режим БД:
  - **существующие** PostgreSQL и MariaDB — спросит параметры подключения и
    проверит доступность;
  - **Docker** — создаст отсутствующие контейнеры (`postgres:18.1`,
    `mariadb:11`) и volume `checkme_pgdata`, `checkme_mariadb_data`;
    существующие контейнеры и volume не пересоздаёт и не удаляет. Новые
    контейнеры публикуются только на `127.0.0.1`;
- пароль администратора `admin` — можно задать свой или сгенерировать (покажет
  один раз);
- выполнить первый деплой сейчас — `y`, если релиз уже есть.

Зависимости установщик проверит и при возможности поставит сам через `apt-get`,
`dnf`, `yum`, `zypper`, `pacman` или `apk`.

Что появится:

- пользователь `checkme`;
- `$APP_DIR/{releases,run,run/logs,solutions,tasks,bin}`;
- `$APP_DIR/run/app.properties` — права `600`;
- `/etc/checkme/deploy.env` — права `600`;
- `/etc/checkme/checkme.env` — JVM-опции;
- `$APP_DIR/.my.cnf` с `protocol=TCP`;
- юниты `/etc/systemd/system/checkme.service`,
  `checkme-deploy.service`, `checkme-deploy.timer`;
- `$APP_DIR/bin/checkme-deploy.sh` и `$APP_DIR/bin/checkme-wait-db.sh`;
- `$APP_DIR/INSTALL.txt` — паспорт установки;
- таймер включён, `checkme.service` добавлен в автозапуск.

Повторный запуск безопасен: каталог установки подставляется из существующего
`deploy.env`, значения предлагаются по умолчанию, секреты не перегенерируются,
старые конфиги сохраняются в `$APP_DIR/backups/install-*`. Установщик не удаляет
базы, контейнеры, volume и файлы решений.

Ограничение MariaDB: код SQL-проверок вызывает `mysql -h localhost -P 3306`,
поэтому MariaDB должна быть на `127.0.0.1:3306`. При других параметрах установщик
предупредит. Порт PostgreSQL задаётся свободно; если `psql` не установлен,
проверяется только TCP. Установщик проверяет `SELECT uuidv7()` в PostgreSQL и
предупреждает, если версия ниже 18. Volume PostgreSQL от версии 16 не
совместим с 18 — для новой установки нужен новый volume (или `pg_upgrade`).

## Проверка после установки

Для каталога по умолчанию `/opt/checkme`:

```bash
systemctl status checkme --no-pager
systemctl status checkme-deploy.timer --no-pager
systemctl list-timers checkme-deploy.timer

readlink -f /opt/checkme/current
cat /opt/checkme/current/VERSION

curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9999/health

sudo journalctl -u checkme -n 100 --no-pager
sudo journalctl -u checkme-deploy -n 100 --no-pager

sudo stat -c '%a %U:%G %n' \
  /etc/checkme/deploy.env \
  /opt/checkme/run/app.properties
```

Ожидаемо: `checkme.service` — `active (running)`, таймер — `active (waiting)`,
`current` указывает на релиз, права конфигов — `600`, `/health` возвращает `200`.
Если сервис не поднялся, смотри `journalctl -u checkme`: `checkme-wait-db.sh`
ждёт доступности обеих БД, а приложение стартует только после Flyway-миграций.

## Обновление

1. Закоммить изменение в `master` и запушь.
2. Дождись `Build and Test` → `Release`.
3. На сервере запусти деплой сейчас:

   ```bash
   sudo systemctl start checkme-deploy.service
   sudo journalctl -u checkme-deploy -n 100 --no-pager
   ```

   Или дождись таймера.

4. Проверь, что `readlink -f /opt/checkme/current` сменился на новый тег.

Повторный запуск при том же теге проверяет, что сервис активен и `/health`
отвечает `2xx`; при необходимости перезапускает его. Принудительно переразвернуть:

```bash
sudo /opt/checkme/bin/checkme-deploy.sh --force
```

`--force` распаковывает релиз в новый уникальный каталог и не удаляет текущий,
пока новый не пройдёт health-check; при провале старый релиз остаётся текущим.

Таймер:

```bash
systemctl list-timers checkme-deploy.timer
systemd-analyze calendar '*-*-* 02:00:00 Europe/Moscow'
```

## Откат

Автоматический откат выполняет `checkme-deploy.sh`, если новый релиз не прошёл
health-check. Вручную (например, после ручного вмешательства):

```bash
ls -1 /opt/checkme/releases
TAG="<старый-тег>"

sudo ln -sfn "/opt/checkme/releases/$TAG" /opt/checkme/.current.new
sudo mv -Tf /opt/checkme/.current.new /opt/checkme/current
sudo systemctl restart checkme
```

Flyway-миграции при откате не отменяются. Миграции должны быть обратно
совместимыми; перед крупными изменениями делай дамп PostgreSQL. Установщик и
деплой бэкапы БД не делают.

## Ограничения

- Нужны Linux и `systemd`; один экземпляр CD на сервер: имена
  `checkme.service`, `checkme-deploy.service`, пользователь `checkme` и
  `/etc/checkme` фиксированы. Меняется только `APP_DIR`.
- Локальная сборка не поддерживается: сервер берёт готовый релиз с GitHub.
- Веб-сервер, HTTPS, DNS и firewall установщик не настраивает.
- Приложение слушает `web.port` на всех интерфейсах. Если порт 9999 не должен
  быть доступен снаружи, закрой его firewall.
- Клиент собирается с `server_url = '/api/'`. Статика лежит в
  `$APP_DIR/current/client`; чтобы открыть UI, нужен внешний веб-сервер, который
  отдаёт статику и проксирует `/api/` на `127.0.0.1:<web.port>` **со срезанием
  префикса** `/api/` (или клиент нужно пересобрать с другим `server_url`).
  Пример для nginx:

  ```nginx
  server {
      listen 80;
      server_name example.test;
      root /opt/checkme/current/client;

      location / {
          try_files $uri /index.html;
      }

      location /api/ {
          proxy_pass http://127.0.0.1:9999/;
          proxy_set_header Host $host;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
      }
  }
  ```
- Если после повторной установки сервис уже был запущен, новый `app.properties`
  применится после перезапуска или деплоя.