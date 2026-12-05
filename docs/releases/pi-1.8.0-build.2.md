# Pi 1.8.0 build.2 — фикс установочного помощника и закрытая живая приёмка

Минирелиз поверх [pi-v1.8.0-build.1](pi-1.8.0-build.1.md): состав (ядро **Pi 1.8.0**, пакеты, патчи, инструменты) не менялся — меняются один установочный скрипт и документация.

## Фикс: `scripts/ensure-context7.mjs` на живом layout ядра 1.8.0

Живая установка build.1 остановилась на шаге `ensure-context7` (exit 2). Корень (вскрыт по факту, 2026-12-05):

1. **`ERR_UNSUPPORTED_ESM_URL_SCHEME`:** `jiti.import(<путь C:\...>)` для TS-модулей адаптера (`config.ts`/`utils.ts`/`types.ts`) уходил в нативный ESM-загрузчик Node, который отвергает голые Windows-пути («protocol 'c:'»).
2. **`Cannot find module 'typebox/value'`:** вне рантайма Pi граф адаптера не резолвит `typebox/*` — в Pi его подменяют virtual modules (`typebox/*` → бандл ядра).

Фикс минимальный: импорты переведены на `file://`-URL, а `typebox`, `typebox/value`, `typebox/compile` отдаются jiti alias'ом, разрешённым из SDK-корня (те же пины, что в virtual-modules ядра; недоступные в фикстурах имена молча пропускаются).

**Почему утёк:** тесты `context7-defaults.mjs` (15/15) гоняют функцию только на синтетических фикстурах (`assertSyntheticPaths`) и не покрывают живой layout адаптера/SDK; последний подтверждённый живой прогон помощника — 2026-11-11 на ядре 1.5.2. Дефект латентный (не регрессия 1.8.0), но блокирует документированный установочный маршрут — поэтому фикс выпущен отдельным тегом.

## Живая приёмка build.1 (2026-12-05, эта машина)

- `verify.ps1 -Profile Both` и `verify.sh --profile Both` по живой установке — **0 failures / 0 warnings**; Patch Check **4/4**; `tests/scripts/run-tests.ps1` — **25/25** (после фикса).
- Канарейки Code и Task (`check-main-model.mjs`, по одному запросу) — **`PI_READY_OK`**, ошибок загрузки расширений **0** (в сессиях сабов `"extension_error"` — 0).
- **Шов `SessionManager.open` (breaking 1.8.0) — не задет** для сценариев сабов: сессии фоновых детей встают в прежнюю структуру `…/<parent-session>/<runId>/run-0/session.jsonl` (сверено с раскладкой до обновления).
- **Мост расходов pi-polza (D.2) — PASS:** записи `customType:"polza-cost"` c `provider:"polza"`, `origin:"background-subagent"` и непустым `runId` от фонового саба на polza-модели.
- **Round-trip саб ↔ супервизор (D.4) — PASS:** `contact_supervisor(need_decision)` → ответ руководителя доставлен сабу (`GOT:ОТВЕЧЕНО`).
- **Headless `turn_end` — PASS:** `pi -p` чист, ошибок boundary/stale ctx нет (вариант «с активной Goal» — NOT TESTED).
- **Миграция model store выполнена вручную:** upstream-миграция покрывает только записи эпохи pi 1.7.0, записи нашей ≤1.6.0 не тронула (проверено: 74 записи остались `"api":"openrouter-images"` даже после новых сессий 1.8.0). Выполнено точное переименование 74 chat-completions image-записей OpenRouter в `"api":"openrouter-chat-images"` (до 1.8.0 этот api имел ровно этот смысл); JSON валиден, бэкап `models-store.json.bak-20261205` сохранён рядом с store. Если каталог моделей будет обновляться штатно (`pi update --models`/`/model`) — записи сверятся с новым каталогом авторов.
- NOT TESTED: визуальный TUI; wake-гонка D.3 и уборка D.7 (TUI-сценарии); честная обрезка D.6 на новой паре (поведение унаследовано от 0.88.0 и в 0.90.0 не менялось); «активная Goal» в headless.
- Установочный опыт: повторный полный `install.ps1 -Apply` **переставляет уже установленное ядро** и упирается в EBUSY на `pi-tui\native\win32`, пока живы процессы `pi`; документированный обход — добирать остаток точечно (`pi install` пакетов профиля, `-Apply -SyncSettingsOnly`, `apply-patches`, `install-launchers`), после чего оба верификатора 0/0.

## Проверки build.2

- `tests/scripts/run-tests.ps1` — **25/25** (после фикса); `check-doc-versions` и `gen-composition --check` — 0/0.
- Живой `ensure-context7.mjs` — PASS на обоих профилях (`CONFIGURED_PRESERVED`, ничего не переписано).
- `verify.ps1`/`verify.sh` по живой установке — **0/0** (дважды: до и после фикса по документации).

## Установка/обновление

Короткий вход: [INSTALL_FOR_AGENTS.md](../../INSTALL_FOR_AGENTS.md). Версии — [runtime lock](../../manifests/runtime.lock.json).
