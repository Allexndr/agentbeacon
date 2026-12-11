# AgentBeacon

Значок в строке меню Mac, который показывает, какой чат Claude или Gemini закончил задачу или ждёт вашего ответа.

**Страница проекта:** https://allexndr.github.io/agentbeacon/

**English page:** https://allexndr.github.io/agentbeacon/en/

![Меню AgentBeacon: чаты, которые ждут ответа, готовы или ещё работают](docs/img/menu.png)

## Что он умеет

- **Ждёт ответа.** Оранжевая плашка `● 1`: агент задал вопрос и без вас дальше не пойдёт.
- **Готово.** На пять секунд значок превращается в зелёную карточку с проектом и задачей и тихо звенит. Клик по карточке открывает этот чат.
- **Не открыто.** Пока вы не посмотрели результат, значок горит: `● 1 ✓ 2`.
- **Меню.** Чаты собраны в группы «Ждут ответа», «Готово, не открыто» и «Работают», плюс счётчик закрытых за день задач и список недавних.
- **Без лишнего шума.** Если Claude открыт на этом самом чате и вы за компьютером, событие сразу считается просмотренным.

Настройки в меню: звук, запуск при входе, показ недавних и срок их хранения.

| Ждёт ответа | Готово | Не открыто |
| --- | --- | --- |
| ![](docs/img/bar-waiting.png) | ![](docs/img/bar-done-card.png) | ![](docs/img/bar-badge.png) |

## Откуда он берёт данные

Приложение только читает локальные файлы состояния, которые уже пишут сами агенты:

- **Claude:** `~/.claude/sessions` и метаданные чатов приложения Claude в `~/Library/Application Support/Claude/claude-code-sessions`;
- **Gemini (Antigravity):** базы SQLite в `~/.gemini/antigravity`, открытые только на чтение.

Никаких сетевых запросов, хуков, доступа к экрану или к Универсальному доступу. Пока файлы не меняются, приложение спит: его будит FSEvents, а раз в 20 секунд срабатывает страховочная проверка.

## Установка

Нужна macOS 13 Ventura или новее, Apple Silicon или Intel.

1. Скачайте [AgentBeacon.zip](https://github.com/Allexndr/agentbeacon/releases/latest/download/AgentBeacon.zip) и распакуйте.
2. Перенесите `AgentBeacon.app` в «Программы».
3. Сборка подписана локально и не заверена Apple, поэтому один раз снимите карантин:

   ```bash
   xattr -dr com.apple.quarantine /Applications/AgentBeacon.app
   ```

4. Откройте приложение. Окна у него нет, только значок в строке меню.

### Сборка из исходников

Нужны Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/Allexndr/agentbeacon.git
cd agentbeacon
sh build.sh
```

`build.sh` собирает приложение под ваш Mac и кладёт его в `/Applications`. `sh build.sh --release` делает универсальную сборку и архив в `dist/`.

## Диагностика

```bash
/Applications/AgentBeacon.app/Contents/MacOS/AgentBeacon --dump   # что приложение видит сейчас
/Applications/AgentBeacon.app/Contents/MacOS/AgentBeacon --watch  # поток событий без интерфейса
```

Переменная `AGENTBEACON_HOME` подменяет домашнюю папку: так можно проверить приложение на выдуманных данных. Скриншоты на этой странице сняты именно так.

## Лицензия

[MIT](LICENSE)
