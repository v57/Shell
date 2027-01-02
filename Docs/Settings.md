# Settings

Shell's settings open on **Features**: what Shell has, and what you can turn off. Then come **Terminal**, **Privacy** and
**About**, and the panes that are the same in every v57 app: **Sounds & Motion**, **Accounts**, **Devices** and
**iCloud**. Shell reopens the pane you used last. See below for where Settings is on your device.

## Search

Type in **Search settings** to find a setting, a feature or a fact by its name or by another word for it, such as "font"
or "theme". Choose a result to go to its row.

## Features

Each feature can be turned off. Off, it is gone from the sidebar, the title bar, the menus and their shortcuts, and its
background work stops. Its data is kept, and it's back when you turn the feature on again.

On the Mac, Linux, Windows and iPad the pane shows Shell's window as a picture: click or tap a part to turn it off or on.
Switch to the list to read about each feature and to change its options. On iPhone there is only the list.

| Feature | What goes while it's off |
|---|---|
| **Recent** | The list of what you opened last. Nothing you open is noted. |
| **Sessions** (computers) | This computer's terminals. Programs running in them go on, out of sight, and the terminals come back with the feature. Monitoring, History and Smart Actions need it and are off with it. |
| **Monitoring** (computers) | The CPU, GPU and power gauges. Nothing is measured. |
| **History** (computers) | The list of past sessions. New commands aren't kept. |
| **Persistent Sessions** (computers) | Their list, their commands and the terminals attached to them. The sessions themselves keep running. |
| **Remote** | Your servers' list and the terminals on them, which close. The servers stay saved, and an action, a database or a web page that goes through one still works. |
| **Web** | Web pages and their tunnels. The pages stay saved. |
| **Databases** | The list and the open connections, which close. The connections stay saved. |
| **Notes** | The list. The notes stay in the vault. |
| **Smart Actions** (computers) | The buttons that run, build and test a project, and Open With. |
| **Files** | The Files panel, its button and its shortcuts. |
| **Actions** | The palette, its shortcut and the runs under way. Your actions are kept. |
| **Authorized Keys** | The panel. Keys on servers stay as they are. On iPhone and iPad it needs Remote. |

Turning off a feature that would end something (a server's terminal, an action that is running) asks first. **Undo** in
the row, ⌘Z, or **Restore Defaults** brings features back.

Some features have options, which are there while the feature is on:

- **Remote** ▸ **SSH public key** ▸ **Copy**: this device's public key, for a server's `authorized_keys`.
- **Databases** ▸ **Sort by** and **Hide unused for a week**: the sidebar's list, as in its own menu.
- **Notes** ▸ **Encrypt new notes**: whether Markdown keeps the file of a new note encrypted. In Shell's vault every note
  is encrypted either way.
- **Actions** ▸ **Create action from session** (iPhone and iPad): makes an action from the commands you typed in the
  open terminal.

## Terminal

- **Text size**: the terminal's text, 9 to 24 pt.
- **Color scheme**: **System**, **Dark** or **Light**, for the whole app. Choose a sample.
- **Background colors**: **With** or **Without**. Without them, terminals and the sidebar's status lines stop drawing
  character backgrounds, and low-contrast text gets the default colour.
- **Animations**: only if you turned Shell's animations off in an earlier version. Turn them on again here; the switch for
  every v57 app is in **Sounds & Motion**.
- **Send as separate commands**: with it on, text you insert is sent a line at a time, as if you pressed Return after
  each. With it off, it is pasted as it is.
- **Insert text** (iPhone and iPad) ▸ **Insert…**: puts text in the open terminal (on iPhone, the newest one).

## Privacy

Who Shell talks to, when and why. Nothing goes to us. See [Privacy and Security](Privacy-and-Security.md).

## Accounts

The same pane as in every v57 app: your accounts, your name and email for Git commits and your key's comment, and the
Apple teams of Xcode projects. See [Vault's guide](https://github.com/v57/Vault/blob/main/docs/README.md).

## iCloud

**Use iCloud** turns iCloud sync on or off for every v57 app on this device. Turning it off asks first. With it off, your
changes stay on this device and nothing more goes to iCloud or iCloud Keychain. What's already there stays, and your other
devices keep it. The pane lists what Shell keeps in iCloud, and what the other v57 apps do.

## On the Mac

### Open Settings

<!-- only: mac -->

Choose **Shell ▸ Settings…** (⌘,). Settings opens in its own window.

<!-- /only -->

<!-- only: linux windows -->

Choose **Settings…** in the **Shell** menu (Ctrl+,). Settings opens over the window; press Esc or click outside it to
close it.

<!-- /only -->

### Persistent sessions

In **Terminal**, while **Persistent Sessions** is on:

- **Make every terminal persistent**: new terminals keep running after you close them, and you reopen them from the
  sidebar. It needs **Sessions**.

<!-- only: mac -->

- **Session tool**, **Keep running after Shell quits** and **Session daemon**: see
  [Local Terminals and Sessions](Local-Terminals-and-Sessions.md#keep-sessions-running-after-shell-quits).

<!-- /only -->

### About

The version, its license, and the updates: **Check for updates automatically** (off until you turn it on) and **Check
Now**.

### Devices

Your devices. Right-click one for **Rename…**, **Lost Device…** and **Remove…**. A lost device moves to **Not Trusted**,
where **Trust Again…** brings it back.

<!-- only: mac -->

The pane also says whether your other devices may sign in to this Mac over SSH, which devices and app keys may, and the
other keys in the Mac's `authorized_keys`. It needs Remote Login on in System Settings.

<!-- /only -->

<!-- only: linux windows -->

### iCloud

iCloud is only on Apple devices, and the **iCloud** pane says so.

<!-- /only -->

## On iPhone and iPad

### Open Settings

Tap the gear at the bottom of the sidebar. Tap **Done** to close it.

### Devices

Your devices. Touch and hold one for **Rename…**, **Lost Device…** and **Remove…**. A lost device moves to **Not
Trusted**, where **Trust Again…** brings it back.
