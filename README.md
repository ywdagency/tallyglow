# Tallyglow

Tallyglow is a macOS menu bar app for keeping track of AI agents. It shows which chats are working, need your input, or have a result ready to review. Click a chat to open it in Codex Desktop or in the Code tab of Claude Desktop.

## Build from source

You need macOS 14 or later and Xcode or the Xcode Command Line Tools. Build on the Mac you want to run it on.

```sh
./build.sh
open build/Tallyglow.app
```

The build uses the macOS SDK and system frameworks. It signs the app ad hoc by default. To sign a local build with a certificate already in your Keychain, set `TALLYGLOW_SIGN_IDENTITY` to its name or fingerprint. macOS may require a trusted signing identity before it lets the app post notifications.

## Create a disk image

```sh
python3 -m venv build/.packaging
build/.packaging/bin/python -m pip install 'dmgbuild==1.6.7'
./package.sh
```

Open `build/Tallyglow-<version>.dmg` and follow the arrow to **Applications**. The image contains a universal build for Apple silicon and Intel Macs. For a public download, sign with a Developer ID and notarize the release. [Apple distribution guidance](https://developer.apple.com/developer-id/).

## Use Tallyglow

**Codex Desktop** works with local chat history. The badge counts unread chats in **Ready**. **F16** and **F17** cycle through recent Codex chats, starting from the last one opened through Tallyglow. **Control–Shift–Command–R** opens the first unread result. Change or disable these shortcuts in **Settings → Alerts**.

**Claude Code** is opt-in. Choose **Settings → Agents → Connect** to add Tallyglow hooks to your user-level Claude Code settings. Click the Tallyglow menu bar item to see recent chats from Claude and Codex in one menu. For terminal sessions, choosing a chat copies its resume command. Use **Disconnect** to remove those hooks before moving or uninstalling Tallyglow.

**Custom agents** can report status from a hook or script. Add one in **Settings → Agents**, then click **Commands…**. Use the same session ID for each event in a session.

**Notifications** are optional. In **Settings → Alerts**, enable macOS notifications and choose whether to receive **Needs Input** and **Ready** alerts. Clicking a Codex notification opens the thread in Codex Desktop. Alerts for agents without a chat link open the Tallyglow menu.

## Local data

Tallyglow reads Codex Desktop’s databases in read-only mode. It uses chat titles, status and read receipts, and checks the end of the latest reply when detecting a question. Codex’s database format can change between releases. If Tallyglow cannot read it, the menu shows that status is unavailable.

Tallyglow keeps its preferences and reported agent events in `~/Library/Application Support/Tallyglow`. Events include the session ID, status, timestamp, and an optional title or workspace folder name. For Claude, Tallyglow also stores the client, Desktop session ID and working directory when available, and records when you open a session from its menu. It reads Claude Desktop’s local session records for titles and read status. Removing a custom agent or disconnecting Claude clears that agent’s stored events and view records. Tallyglow processes Claude’s raw hook input in memory.

All monitoring and event storage happen on your Mac. Chat titles may appear in Notification Center or on the lock screen, depending on your macOS notification preview settings.

## License

Tallyglow is available under the [MIT License](LICENSE). Icon artwork from Lucide has [separate license notices](Lucide-LICENSE.txt).
