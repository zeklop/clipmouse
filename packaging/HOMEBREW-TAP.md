# Homebrew и выпуск ClipMouse

Cask находится в `Casks/clipmouse.rb` этого репозитория. При переходе со старого tap сначала проверьте его URL через `brew tap-info zeklop/tap`. Короткая команда без URL указывает на прежний репозиторий.

## Установка

```sh
brew tap zeklop/tap https://github.com/zeklop/clipmouse
brew trust --cask zeklop/tap/clipmouse
brew install --cask zeklop/tap/clipmouse
```

Команда trust разрешает Homebrew выполнять код этого cask. Проверьте его перед подтверждением. В старых версиях Homebrew без команды trust пропустите этот шаг. Закройте приложение перед обновлением. При удалении флаг `--zap` стирает историю, сниппеты, резервные копии и настройки.

## Подготовка выпуска

1. Обновите номер версии в исходниках и документации. Сохраните упоминания старых версий в истории изменений и предупреждениях о резервных копиях.

   | Файл | Что проверить |
   | --- | --- |
   | [Resources/Info.plist](../Resources/Info.plist) | Одинаковые `CFBundleShortVersionString` и `CFBundleVersion` в формате `X.Y.Z` |
   | [README.md](../README.md) и [README.ru.md](../README.ru.md) | Прямая ссылка на DMG, описание и ссылка на тег в разделе о версии, подпись внизу |
   | [permissions.md](../docs/permissions.md) и [permissions.ru.md](../docs/permissions.ru.md) | Номер версии в тексте и имя DMG в команде проверки SHA-256 |
   | [docs/index.html](../docs/index.html) | Ссылка и надпись на кнопке загрузки, подвал, параметр `v` у `app.js` |
   | [docs/app.js](../docs/app.js) | `inst_dmg_btn` и `foot_left` в обоих языковых блоках |
   | [docs/assets](../docs/assets) | Версия на снимках «О программе» и About, актуальность остальных снимков. Используйте только тестовые данные |

2. Выполните `make check`, затем `make dmg`. Проверьте приложение из образа на чистой учётной записи, включая первый запуск, разрешения, обе локализации и обновление с предыдущей версии. Сохраните проверенный образ. Повторный запуск `make dmg` перезапишет его.
3. Из корня проекта запустите команды ниже. Скрипт обновит версию и SHA-256 в [cask](../Casks/clipmouse.rb) и [установщике](../docs/install.sh) по одному и тому же образу.

   ```sh
   version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
   dmg=".build/ClipMouse-$version.dmg"
   hdiutil verify "$dmg"
   shasum -a 256 "$dmg"
   scripts/update-cask-sha.sh
   git diff -- Casks/clipmouse.rb docs/install.sh
   ruby -c Casks/clipmouse.rb
   bash -n docs/install.sh
   ```

4. Проверьте установщик в тестовой среде с системным Bash macOS. Команда `bash -n` проверяет только синтаксис. Перед коммитом выполните `git diff --check` и `make check`. Подготовьте коммит для тега `v$version`. До обновления основной ветки загрузите проверенный файл в релиз для этого коммита. Проверьте, что URL релиза отдаёт тот же SHA-256. После повторной сборки DMG проверку нужно начать заново.
5. Обновите основную ветку с cask и сайтом. После сборки [GitHub Pages](https://zeklop.github.io/clipmouse/) проверьте обе языковые версии сайта и все три способа установки — вручную из DMG, через Homebrew и через скрипт с сайта. Не заменяйте опубликованный DMG другим файлом под тем же номером версии.
