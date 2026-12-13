# Pi 1.10.0 build.1 — ядро Pi 1.10.0, pi-polza 0.3.2 и фикс верификатора

Выпуск поверх [pi-1.8.0-build.3](pi-1.8.0-build.3.md).

## Что изменилось

1. **Ядро Pi `1.8.0 → 1.10.0` (оба профиля):**
   - Обновлены `manifests/runtime.lock.json`, оба `profiles/{code,task}/settings.template.json` (`lastChangelogVersion: "1.10.0"`), `config/lab-stand.example.json` и сводная таблица `docs/components/composition.md`.
   - Заметные улучшения ядра `1.9.0–1.10.0`: вход Google AI Ultra (Gemini 4), GPT-6.3 Astra, ускоренный рендеринг длинных транскриптов и кириллицы (в ~8×), дедупликация `AGENTS.md` и расширений по регистру пути на Windows, автоуборка дочерних процессов stdio MCP на Windows, фикс отображения текущей модели в `before_agent_start`.
   - Все остальные 14 пакетов профилей, патчи и внешние инструменты сохранены без изменений.

2. **`pi-polza` `0.3.1 → 0.3.2`** (`commit 1ae5581850b17d0cbc6afa5eeeecc5a53ca9af18`, аннотированный тег `v0.3.2`, объект `5364835cc18b8e01a4c6a7d086b006a98a2bf00c`):
   - **Консервативный расчёт `maxTokens` на проводе (`mapper.ts`):** при конфликте `maxCompletionTokens` между каталогами Polza и OpenRouter в запрос уходит минимум `Math.min(polza, openrouter)` (при сохранении честного provenance и записи конфликта в `ResolvedModel`); при неизвестном (`null`) пределе вместо полного `contextWindow` (до `1 000 000`) применяется безопасный потолок `Math.min(contextWindow, 131072)`.
   - **Проверенные overrides (`overrides/models.ts`, `metadata/resolver.ts`):** добавлена поддержка поля `supportedThinkingEfforts` и две подтверждённые записи для `minimax/minimax-m4` (`maxCompletionTokens: 262144` и `supportedThinkingEfforts: ["low", "high", "xhigh", "max"]` — скрывает отвергаемые upstream уровни `medium`/`minimal`, сохраняя `off: null` до прямого `offVerified`).
   - **Защита при HTTP `400` (`http-400.ts`, `stream-accounting.ts`):** при явном числовом потолке от upstream (`max tokens > N`, строгое правило `1024 <= N < sent`) — не более одного повтора с `N` и кеш только в памяти процесса (без скрытых файлов на диске); на «голом» `400` повтор не выполняется; на любом неудавшемся `400` в `anomalies` и `stderr` (`[polza-400]`) пишутся только безопасные технические параметры запроса и `trace_id` без промптов и ключей.
   - **Ручной диагностический скрипт:** `npm run probe:limits -- <model-id>` в репозитории `pi-polza`.

3. **Фикс верификатора `scripts/common.ps1` (`Get-CredentialEnvOverrides`):**
   - Под `Set-StrictMode -Version 2.0` прямой доступ к `$models.providers` и `$provider.apiKey` падал с `PropertyNotFoundStrict` и обрывал `verify.ps1`, если в `models.json` присутствовал валидный пользовательский блок провайдера только с `modelOverrides` (без `apiKey`).
   - Исправлено через безопасную проверку `PSObject.Properties['providers']` / `PSObject.Properties['apiKey']` + проверку типа `[string]`. Добавлен регресс-тест в `tests/scripts/run-tests.ps1`.

## Разбор breaking change Pi `1.8.0 → 1.10.0`

Единственное breaking change ядра (`CHANGELOG.md` 1.10.0): инструмент `codemode` возвращает пустой список из `reachesTools` (`dist/extensions/codemode/tool.js:150` → `reachesTools: () => []`), а для отложенной регистрации инструментов введён новый API `pi.registerPendingNamespace(namespace, ready)`.

- **`tool_search`** продолжает возвращать `"all"` (`dist/extensions/tool-search/tool.js:65`) — не задет.
- **Прямые прокси `mcp` / `mcp__<server>`** у `pi-mcp-adapter@7.0.1` подключаются самостоятельно — проверено живьём в текущей сессии (`mcp({})`, `mcp({ server: "context7" })`).
- **Известное ограничение (`codemode` + ленивые MCP-серверы):** `pi-mcp-adapter@7.0.1` ещё не переведён апстримом на `registerPendingNamespace` и опирается на `reachOf("codemode", input)` в `tool_call` для предрегистрации серверов; в канонических профилях Code/Task `codemode` по умолчанию выключен (`defaultTools` не добавляет `+codemode`). Локальный патч адаптера сознательно не вводился — дожидаемся апстрима.
- **Известное ограничение (`pi-subagents@0.90.0` + встроенный MCP):** `child-session.js` использует синтетический `tool_call` с `toolName: "codemode"` для ожидания готовности `builtin:mcp`. В канонических профилях сборки `builtin:mcp` отключён (`extensions: ["-builtin:mcp"]`), поэтому штатный маршрут не задет.
- **Косметический drift форкнутых сабов (LOW):** `pi-subagents` `LOADOUT_SECTIONS` пока не включает новые секции системного промпта `codemode` (1.9.0) и `model` (1.9.1).

## Проверки (выполнены 2026-12-13)

- **Провайдер `pi-polza v0.3.2`:** `npm test` — **193 PASS / 0 FAIL / 47 SKIP** (включая `tests/startup-native.test.ts` 8/8 PASS и новые офлайн-тесты всех 4 слоёв; 47 пропусков в `stream-native.test.ts` предсуществующие под бандл Pi 1.0.2); `npm pack --dry-run --ignore-scripts` — 46 файлов; независимое read-only ревью `APPROVED WITH MINOR NOTES` (P2-замечания закрыты до тега).
- **Рабочие профили Code и Task обновлены до `pi-polza v0.3.2` (`1ae55818...`) на Pi `1.10.0`:**
  - `DefaultResourceLoader` на установленном Pi `1.10.0`: Code — **15 расширений, 0 ошибок, 0 diagnostics**; Task — **10 расширений, 0 ошибок, 0 diagnostics** (Trace и background-tasks остаются выключенными).
  - `node scripts/ensure-context7.mjs --check` — `PASS CONFIGURED_PRESERVED` в обоих профилях.
  - `scripts/apply-patches.ps1 -Profile Both -Mode Check` — **7/7 PASS** (4/4 Code, 3/3 Task).
  - `scripts/verify.ps1 -Profile Both` — **0 failures / 0 warnings** (включая `models.json` с `openrouter` `modelOverrides` без `apiKey`).
  - `bash scripts/verify.sh --profile Both` — **0 failures / 0 warnings**.
  - `tests/scripts/run-tests.ps1` — **26/26 PASS** (включая новый регресс-тест `Get-CredentialEnvOverrides`).
  - Док-гейты (`check-doc-versions.mjs`, `gen-composition.mjs --check`) и `safety-check` — **0/0**.

## Ограничения (`NOT TESTED`)

- Живой скрипт `+codemode` с вызовом ленивого MCP-сервера через `pi-mcp-adapter@7.0.1` на Pi `1.10.0` не выполнялся (зафиксировано как известное ограничение выше).
- Дочерняя сессия `pi-subagents@0.90.0` со включённым `builtin:mcp` не проверялась (в сборке `builtin:mcp` выключен).
- Новые платные вызовы live-моделей (`check-main-model.mjs`, `minimax/minimax-m4`), визуальный TUI и нативные POSIX-машины в этом срезе не прогонялись (живые пробы MiniMax M4 переиспользованы из сессии 2026-12-13).

## Установка/обновление

Короткий вход: [INSTALL_FOR_AGENTS.md](../../INSTALL_FOR_AGENTS.md). Версии — [runtime lock](../../manifests/runtime.lock.json) и [packages lock](../../manifests/pi-packages.lock.json).
