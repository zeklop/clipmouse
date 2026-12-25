# First launch and permissions

[По-русски](permissions.ru.md) · [Installation](../README.md)

## 1. Open the app anyway

ClipMouse isn’t notarized by Apple. Download the disk image from [GitHub Releases](https://github.com/zeklop/clipmouse/releases). To check the 0.2.1 download, run this command in Terminal.

```sh
shasum -a 256 ~/Downloads/ClipMouse-0.2.1.dmg
```

Compare the result with the `sha256` field in the [cask](../Casks/clipmouse.rb) **for the same version**. A match confirms that the files are identical. It doesn’t establish who published them. Stop if the checksum differs, the image is damaged or macOS reports malware.

Drag ClipMouse to Applications and open it from there. If macOS can’t verify the developer, proceed only if you trust the source. Go to **System Settings → Privacy & Security**, find the message about ClipMouse and select **Open Anyway**. See [Apple’s guide to opening apps safely](https://support.apple.com/en-us/102445).

## 2. Clipboard access

To keep a history, choose **Always Allow** for ClipMouse under **Privacy & Security → Clipboard**. Copy a short sentence in Notes, then click the scissors in the menu bar. Terminal is excluded by default.

## 3. Accessibility

Enable ClipMouse under **Privacy & Security → Accessibility** for automatic paste and middle-button remapping. If it’s missing, click **+** and select ClipMouse in Applications. You can copy from the menu and press ⌘V yourself without this permission.

<img src="assets/permissions-accessibility-en.png" width="640" alt="ClipMouse switch in the Accessibility pane of System Settings">

## Troubleshooting

- **A shortcut doesn’t open the menu.** Check whether another app uses it. If ClipMenu is running, try ⌃⌥V and ⌃⌥B.
- **An item was copied but didn’t paste.** Automatic paste is off by default. If it’s on, check Accessibility, the active window and Secure Keyboard Entry. Focus the intended field and press ⌘V.
- **The middle button stopped working after an update.** Check the remapping preference, Karabiner and the app’s code signature. If the permission record is stale, use `tccutil reset Accessibility dev.zeklop.clipmouse` as a last resort. This removes ClipMouse’s Accessibility permission. Grant it again in System Settings.
