# Pi 1.8.0 build.1 — ядро 1.8.0 и пачка плагинов

Ядро **Pi 1.6.0 → 1.8.0** (через промежуточные 1.6.1 и 1.7.0) и четыре пакета профилей: **pi-subagents 0.88.0 → 0.90.0** + **pi-intercom 0.18.1 → 0.19.0** строгой парой, **pi-goal-x 0.34.1 → 0.35.6**, **@juicesharp/rpiv-todo 2.15.0 → 2.16.0**. Остальные 11 пинов, патчи, дефолтные модели, настройки Goal X и внешние инструменты не менялись. Решение принято по глубокому исследованию 2026-12-05 (четыре параллельные полосы + двойная сверка оркестратором).

## Дельта ядра

| Что | Было | Стало |
|---|---|---|
| `@earendil-works/pi-coding-agent` | 1.6.0 | **1.8.0** (1.6.1 — 25.11, 1.7.0 — 27.11, 1.8.0 — 03.12.2026) |
| Внутренние пакеты ядра (`pi-ai`, `pi-tui`, `pi-mcp`, `pi-codemode`, `pi-agent-core`) | 1.6.0 | **1.8.0** (пины точные) |
| `@earendil-works/pi-schema` | транзитивный dep `pi-ai` (1.6.0) | прямая зависимость ядра 1.8.0 (JSON Schema validation без eval) |
| `cross-spawn` | 7.0.6 | 7.1.2 — закрыты GHSA-ghv9-86vm-4v8m (critical, command injection на Windows) и два high |
| `minimatch` | 11.0.3 | 11.0.9 — закрыты 3 GHSA; GHSA-3924 (low) остаётся до 11.0.10 |
| Node engines | `>=22.19.0` | `>=22.19.0` — не изменилось |

Публичные API (сверка локального 1.6.0 против тега 1.8.0): из **~143 фактических биндингов** (134 именованных импорта + 4 namespace + динамические) 15 пакетов профилей **все существуют, удалено 0**. Экспортные поверхности: `pi-tui` +6 (178 → 184, удалённых 0), ядро +3 (`SHELL_COMMAND_ENV_VAR`, `ShellConfig`, `UsageRecord`), `pi-ai` +6. Контракт `render(width): readonly string[]` и кэш `Container` — **байт-в-байт стабильны**; `super.render(` — 0 вхождений, мутаций результата рендера — 0. `virtual-modules.js` (что видят расширения) — **байт-идентичен** 1.6.0 ↔ 1.8.0.

Настройки: дифф `docs/settings.md` ядра — удаление `enableInstallTelemetry` и замена `showCacheMissNotices` на `notices.*`; все поля шаблонов (`cacheWarming`, `extensions: ["-builtin:mcp"]`, `images`/`terminal`/`memory`, `packages`) остаются валидными.

## Дельта пакетов профилей

| Пакет | Было | Стало | Зачем |
|---|---|---|---|
| `pi-subagents` | 0.88.0 | **0.90.0** | Windows-фиксы (EPERM-краш статуса, Git Bash-панели), очистка завершённых workflows с диска, watchdog не предлагает откатить одобренное супервизором изменение, дети не заливают prompt-cache |
| `pi-intercom` | 0.18.1 | **0.19.0** | сессии не пропадают при долгих тулах, брокер переживает ребут, поздний reply доставляется, `noWake`, deferred-инструмент −4.2 КБ на запрос |
| `pi-goal-x` | 0.34.1 | **0.35.6** | волна фиксов prompt-cache, честный token-бюджет, auditor/Oracle реально грузят SDK-пакеты (закрыт наш issue #108) |
| `@juicesharp/rpiv-todo` | 2.15.0 | **2.16.0** | завершённые задачи больше не исчезают при старте саба |

Пара subagents↔intercom обновлена **строго вместе** (скрытые контракты `pi.idle-wake.v1` и `intercom:session-identity` проверены в тегах обеих новых версий — сохранены). Порядок загрузки goal-x **раньше** intercom сохранён (workaround `turn_end`). Поле `results[].sessionPath`, которое читает мост `pi-polza` (учёт расходов сабов), в 0.90.0 сохранено (сверены байты `result-watcher.js` тега v0.90.0). У `pi-goal-x` 0.35.x появился новый дефолт `maxIdleTurns: 4` — настройки Goal X **не менялись** (правило владельца), дефолт задокументирован здесь.

## Breaking changes ядра 1.6.1–1.8.0 и разбор по составу

| Breaking | Версия | Задет наш состав? | Доказательство |
|---|---|---|---|
| `showCacheMissNotices` → `notices.*`, удалён API `get/setShowCacheMissNotices` | 1.6.1 | Нет | 0 вхождений в 15 пакетах и в шаблонах/конфигах (двойной grep) |
| Удалена телеметрия (`enableInstallTelemetry`, `PI_TELEMETRY`) | 1.7.0 | Нет | 0 вхождений там же |
| `getShellConfig()` → `commandTransport:"env"` для Git Bash на Windows | 1.8.0 | Нет | ни один пакет не зовёт `getShellConfig`; `pi-mcp-adapter` несёт собственную shell-логику (`dist/utils.js`) |
| `SessionManager.open(path)` без `sessionDir` — новые сессии (/new, /fork, /clone) уходят в каталог cwd | 1.8.0 | **Да** | `pi-subagents` зовёт `open(file, undefined, cwd)` и в 0.88.0, и в 0.90.0; вынесено в живую приёмку |
| rename `openrouter-images` → `openrouter-chat-images` | 1.8.0 | **Да** | в живом `models-store.json` 74 записи `"api": "openrouter-images"`; миграция на загрузке заявлена авторами, проверяется приёмкой |
| Windows MCP `command` со встроенными аргументами падает (фикс cross-spawn) | 1.8.0 | Нет | наши команды серверов однословные (`config/mcp.example.json`), живой конфиг пуст |

Поведенческие сдвиги, которые нам на пользу: закрытие консоли/смерть терминала Windows теперь корректно эмитят `session_shutdown` (1.6.1 + 1.8.0) — консолидация памяти при закрытии окна на 1.6.0 фактически не выполнялась, на 1.8.0 выполняется; две `prompt()` к простаивающей сессии в один тик больше не конфликтуют (вторая в очередь) — шов idle-wake пары subagents/intercom проверяется пробой D.3; печать/JSON/RPC честнее сообщают о битом `models.json`.

## Проверки

Репозиторные гейты (2026-12-05, до установки):

- `node scripts/check-doc-versions.mjs .` — 0/0; `node scripts/gen-composition.mjs --check .` — состав свежий (15 пакетов, Pi 1.8.0).
- `tests/scripts/run-tests.ps1` — **25/25**.
- `scripts/verify.ps1 -RepositoryOnly -Profile Both` — **0 failures / 0 warnings**; Patch Check — все 4 патча PASS.
- `bash scripts/verify.sh --profile Both --repository-only` (git-bash) — **0 failures / 0 warnings**.
- Полный `verify` против живой установки выполняется после установки: до неё сверка нового манифеста со старой живой установкой 1.6.0 даёт ожидаемые отказы слоя install-integrity.

Замечание о среде (не дефект сборки): на этой машине каталог модулей PowerShell 7.7 из WindowsApps в `PSModulePath` затеняет системный `Microsoft.PowerShell.Utility` Windows PowerShell 5.1 — `Get-FileHash` и соседние cmdlet'ы перестают грузиться во всех PS-5.1-скриптах. Прогоны выполнены с пофайловым workaround (чистый `PSModulePath` 5.1); системные настройки не менялись, находка передана владельцу.

Живая приёмка (канарейки Code/Task, D-пробы стыков, швы 1.8.0) **выполнена 2026-12-05** и закрыта: канарейки обоих профилей `PI_READY_OK`, ошибок загрузки расширений 0, `verify.ps1`/`verify.sh` по живой установке 0/0, Patch Check 4/4, мост расходов pi-polza (D.2) и round-trip саб↔супервизор (D.4) PASS, headless `turn_end` чист, шов `SessionManager.open` не задет (раскладка сессий сабов прежняя). Миграция model store: upstream не тронул записи эпохи ≤1.6.0 — выполнено вручную (74 записи `openrouter-images` → `openrouter-chat-images`, бэкап `models-store.json.bak-20261205`). Установочный помощник `ensure-context7` на живом layout 1.8.0 потребовал фикса — см. [pi-1.8.0-build.2](pi-1.8.0-build.2.md). NOT TESTED: визуальный TUI, D.3/D.7 (TUI-сценарии), D.6 на новой паре, headless с активной Goal.

## Установка (Windows, эта машина)

Механика EBUSY не изменилась: `npm install -g` падает на `pi-tui\native\win32\win32-platform.node`, пока живы процессы ядра; нужен `herdr server stop` и ноль процессов `pi-coding-agent` (пост-скриптов в пакете нет, нативный модуль приезжает готовым). Preserving tail: `install.ps1 -SyncSettingsOnly` → `apply-patches -Mode Apply` → `-Mode Check` → `install-launchers.ps1` → `verify.ps1`. Известная грабля прошлого среза: прерванная установка оставляет неполный вложенный `openai` (симптом сабов — `Cannot find module … turns.mjs`), лечится точечным npm-ремонтом.

## Ограничения

- Визуальный TUI глазами не проверялся.
- Переносимый стенд `lab-stand.ps1` на этой машине не поднимается (ACL предков `Authenticated Users` → `UNTRUSTED_ANCESTOR_MUTATION`), общие ACL не правятся.
- Построчные диффы апстрим-коммитов не сверялись; содержательные обещания авторов релиз-ноутов — их заявления.
- `pi-background-tasks` остаётся установленным и выключенным (2.6.2); его peer-диапазоны не покрывают ядро 1.x и раньше не покрывали 1.6.0.
- GHSA-3924 (low, minimatch) остаётся открытым до выпуска ядра с 11.0.10.

## Установка/обновление

Короткий вход: [INSTALL_FOR_AGENTS.md](../../INSTALL_FOR_AGENTS.md). Версии — [runtime lock](../../manifests/runtime.lock.json).
