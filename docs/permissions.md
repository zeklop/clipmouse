# First launch and permissions

[По-русски](permissions.ru.md) · [Installation](../README.md)

## 1. Open the app anyway

ClipMouse isn’t notarized by Apple. Download the disk image from [GitHub Releases](https://github.com/zeklop/clipmouse/releases). To check the 0.2.5 download, run this command in Terminal.

```sh
shasum -a 256 ~/Downloads/ClipMouse-0.2.5.dmg
```

Compare the result with the `sha256` field in the [cask](../Casks/clipmouse.rb) **for the same version**. A match confirms that the files are identical. It doesn’t establish who published them. Stop if the checksum differs, the image is damaged or macOS reports malware.

Drag ClipMouse to Applications and open it from there. If macOS can’t verify the developer, proceed only if you trust the source. Go to **System Settings → Privacy & Security**, find the message about ClipMouse and select **Open Anyway**. See [Apple’s guide to opening apps safely](https://support.apple.com/en-us/102445).

## 2. Clipboard access

In the welcome window, click **Set Up…** next to **Clipboard**. You can also go to **System Settings → Privacy & Security → Clipboard**. Choose **Always Allow** for ClipMouse to keep a history.

## 3. Accessibility

If you prefer to paste with ⌘V, you can skip Accessibility and click **Done** in the welcome window.

For automatic paste or middle-button remapping, click **Set Up…** next to **Accessibility** and enable ClipMouse in System Settings. If it’s missing, click **+** and select ClipMouse in Applications. To paste automatically, also turn on **Settings → General → Paste automatically after selection** in ClipMouse.

<img src="assets/permissions-accessibility-en.png" width="640" alt="ClipMouse switch in the Accessibility pane of System Settings">

## 4. Try history and search

1. In Notes, copy “Wednesday plans” and then “shopping list” in two separate steps. Move the cursor to a blank line. ClipMouse excludes Terminal by default.
2. Press ⌘⇧V or click the scissors in the menu bar. You should see “shopping list” at the top.
3. With the history menu open, press ⌘F and type “Wednesday”. Select “Wednesday plans” and press Return.
4. If automatic paste is off, press ⌘V on a new line in Notes. You should see the first phrase.

## Troubleshooting

- **A shortcut doesn’t open the menu.** Check whether another app uses it. If ClipMenu is running, try ⌃⌥V and ⌃⌥B.
- **An item was copied but didn’t paste.** Automatic paste is off by default. If it’s on, check Accessibility, the active window and Secure Keyboard Entry. If ClipMouse says the clipboard changed, select the item again before pasting.
- **The middle button stopped working after an update.** Check the remapping preference, Karabiner and the app’s code signature. If the permission record is stale, use `tccutil reset Accessibility dev.zeklop.clipmouse` as a last resort. This removes ClipMouse’s Accessibility permission. Grant it again in System Settings.
