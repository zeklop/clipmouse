# Homebrew Tap: ClipMouse

> **Статус (19.12.2026):** отдельный репозиторий `zeklop/homebrew-tap` объединён
> с `clipmouse`. Tap подключается из корня репозитория `clipmouse` по явному URL:
> `brew tap zeklop/tap https://github.com/zeklop/clipmouse`.
> Короткий `brew tap zeklop/tap` без URL больше не работает — Homebrew ищет
> отдельный репозиторий `zeklop/homebrew-tap`.
>
> Свежий Homebrew требует явного доверия сторонним тапам: после подключения
> нужен `brew trust zeklop/tap` (или `brew trust --cask zeklop/tap/clipmouse`).

## Установка пользователями

```bash
brew tap zeklop/tap https://github.com/zeklop/clipmouse
brew trust zeklop/tap
brew install --cask zeklop/tap/clipmouse
```

Пользователям старого отдельного tap нужно сначала выполнить `brew untap zeklop/tap`.

## Обновление при релизе

1. Собрать DMG: `make dmg`
2. Обновить SHA256: `scripts/update-cask-sha.sh`
3. Проверить diff: `git diff Casks/clipmouse.rb`
4. Закоммитить и запушить `clipmouse` (cask лежит в том же репозитории):
   ```bash
   git add Casks/clipmouse.rb
   git commit -m "cask: clipmouse v0.2.0"
   git push
   ```
5. GitHub Release: `gh release create v0.2.0 .build/ClipMouse-0.2.0.dmg`
