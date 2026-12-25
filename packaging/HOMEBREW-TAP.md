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

1. Укажите новую версию в обоих полях `Resources/Info.plist`. Проверьте README на обоих языках, кнопку загрузки и подвал в `docs/index.html` и `docs/app.js`.
2. Выполните `make check`, затем `make dmg`. Проверьте приложение на чистой учётной записи, включая первый запуск, разрешения, обе локализации и обновление с предыдущей версии.
3. Подготовьте данные релиза из **этого же образа**.

   ```sh
   version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
   dmg=".build/ClipMouse-$version.dmg"
   hdiutil verify "$dmg"
   scripts/update-cask-sha.sh
   git diff -- Casks/clipmouse.rb docs/install.sh
   ruby -c Casks/clipmouse.rb
   bash -n docs/install.sh
   ```

4. Подготовьте коммит для тега `v$version`. До обновления основной ветки загрузите проверенный файл в релиз для этого коммита. Проверьте, что URL релиза отдаёт тот же SHA-256. После повторной сборки DMG проверку нужно начать заново.
5. Обновите основную ветку с cask и сайтом. Проверьте ссылки и установку всех трёх вариантов. Не заменяйте опубликованный DMG другим файлом под тем же номером версии.
