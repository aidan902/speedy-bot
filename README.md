# Speedy Bot

A small Mac app for techs who live in ScreenConnect and ChatGPT. It removes the repeated hand work of a remote session.

## What it does

1. **Screenshots paste themselves into ChatGPT, Claude or Grok.** Tick the chat apps you use. Take a screenshot (Cmd+Shift+3, 4 or 5), then do whatever you chose as the trigger. The screenshot lands in the message box, once per screenshot. The trigger can be:
   - moving the pointer onto the ChatGPT window (the default, no click, no waiting),
   - a double-click or a triple-click in ChatGPT,
   - a keyboard shortcut you record (a mouse button set to send a keystroke works too).

   With the pointer trigger you can also set an age limit: a screenshot that has waited longer than, say, 30 seconds no longer pastes by itself and needs a double-click.
2. **Cmd+Shift+V types into ScreenConnect.** In a remote session, the shortcut types your copied text into the remote machine key by key. It works on login screens and prompts where paste does not. Esc stops it. You can record a different shortcut.
3. **Cmd+Shift+2 captures the ScreenConnect window.** One press takes a screenshot of the whole session window, no dragging, and handles it like any other screenshot. macOS asks for the Screen Recording permission the first time. You can record a different shortcut.
4. **Cmd+Space and Cmd+Tab go to the remote machine (optional).** macOS keeps both for itself: Spotlight and the app switcher open on your Mac, and the session never sees the keys. Switch on "Send ⌘Space and ⌘Tab to the ScreenConnect session" and the pointer decides. With a session in front and the pointer over its window, both are handed to the session: on a remote Mac, Cmd+Space opens Spotlight there and Cmd+Tab (Cmd+Shift+Tab to go back) switches apps there. With the pointer anywhere else, both work on your Mac as always. Each shortcut can be switched off on its own. Off until you turn it on.
5. **Screenshots filed by incident (optional).** Switch on "Save screenshots for documentation", give it the incident number, and every screenshot is also saved as
   `~/Documents/SpeedyBot Documentation/#INC - 12,345/#INC - 12,345 2026-09-30 at 11.04.12.png`.

6. **Multi Ping.** A second page of the window (sidebar > Multi Ping). Ping several devices from the remote machine, each in its own PowerShell window, without typing on the remote side:
   - **Read from session** types one PowerShell line into the session that prints the machine's address, network size and gateway, and reads the answer back (through ScreenConnect's clipboard sharing, or straight off the screen). Or type the address in yourself.
   - Type the devices as a list, one per line, only the end of each address: `.1`, `.3`, or `.36.200` for the other half of a /23. Ranges (`.10-.20`) and full addresses work too. Beside the list, every address is shown with the exact command line it gets.
   - Pick the command: `ping -t`, `ping`, `tracert`, `pathping`, `nslookup`, a port check with `Test-NetConnection`, `arp -a` for the MAC address, or your own line with `{ip}` in it. With **Apply to all** ticked every device gets it; untick it and each row has its own menu. Each row also has a check box: untick a device to leave it out this time without deleting it.
   - **Open N PowerShell windows** brings the session to the front and opens every window at once, then tiles the new windows side by side or stacked (your choice). A plain PowerShell window is opened through the Run dialog (Win+R) and the script is pasted into it from ScreenConnect's shared clipboard; Speedy Bot presses Return only after it has seen on screen that the pasted text is its own, and types the script instead when the clipboard is not shared (the Run dialog itself only takes 259 characters). The PowerShell that runs is shown on the page. Esc stops the typing. If Win+R does not reach your remote, switch to "the PowerShell window that is in front".
   - **UniFi.** With your UniFi Network controller and an API key under Settings…, the page notes which site, switch and port the remote machine is on (and labels the devices you ping with what UniFi calls them). The key is kept in your keychain. Create one in UniFi Network under Settings › Control Plane › Integrations.

7. **Control from outside: a Logitech keypad key, Shortcuts or a script.** Speedy Bot answers `speedybot://` links:

   | Link | What it does |
   |---|---|
   | `speedybot://toggle` | Off, or back to whichever of On and Auto you were using |
   | `speedybot://on` / `auto` / `off` | Switch to that mode |
   | `speedybot://start` | Just make sure Speedy Bot is running |
   | `speedybot://show` / `multiping` | Open the window, or the Multi Ping page |

   A link that has to start Speedy Bot starts it in the background, without its window. Each change shows a short note on screen. Links only switch modes and open the window; nothing a link can ask for types, pastes or sends anything. From Terminal: `open -g speedybot://toggle`.

   **Logitech MX Creative Keypad (Logi Options+).** Install the Speedy Bot plugin from the `LogiPlugin` folder and drag **Speedy Bot On/Off** onto a key: the key shows the live state (green On, orange Auto, red Off) and a press toggles it. The action and setting keys reach Speedy Bot through a local system notification that only programs on this Mac can post, plus a press file only the plugin writes, so unlike `speedybot://` links no web page can make it type, capture or change a setting. `LogiPlugin/build.sh` builds and installs the plugin (needs `brew install dotnet`); `python3 LogiPlugin/add-keypad-page.py` then adds a ready-made **Speedy Bot** page to the keypad, leaving your other pages alone: top row **On** (green), **Off** (red), **Auto** (orange), the current mode lit; middle row **Auto send** on/off, **Type** the clipboard into the session like ⌘⇧V (purple), **Ticket** (shows the incident number; a press opens a page with the three recent ones on top and New at the bottom middle; the number is forgotten every evening at 7 pm); bottom row **Capture** the session like ⇧⌘2, **Password** (orange: search the 1Password on this Mac and type the chosen password into the session key by key, never through the clipboard. The logins saved for the site in the remote browser's address bar, read off the session window, come first and the best one is chosen in advance, so Password then Password again types it; ↑ and ↓ move the highlight and Return types the highlighted login with the row's first button (Password unless you move another button there; it is drawn brighter on the highlighted row), ⌥Return types the username, Tab and password. A panel in 1Password's style, as tall as the session window, opens against its right side (the left side when there is no room) with every login, the five likeliest first (the page's, the machine's, then the ones used lately) and the rest below in a scrolling list: click a row to type it the suggested way, or press 1 to 5 for the suggestions; each row reads Password, the login's details, Username, Username + Password (right-click a button, or use Settings, to move them), and the search box narrows the list. Drag the panel's edge to change its width (kept for next time); narrower than a row, it scrolls sideways. On a Windows sign-in screen or admin prompt in the session (no web address showing), Password again, a click on the row or 1 to 5 sign straight in (the Password button, and so Return, is refused where Windows shows a User name box, since the password would show there): .\\user (that PC's own account, when the saved name is plain), Tab, password, Enter, or just password and Enter when Windows only shows a Password box; a lock screen is woken first with a Shift tap, and it stops at Ctrl+Alt+Delete or a PIN. The login picked on a machine is remembered (only which item, never the password) and chosen first there next time, and suggested on machines whose names start the same. Without the keypad, ⌃Space in a session does the same, and each tech can choose their own (Settings, Type into ScreenConnect; a shortcut with ⌘ or ⌥ alone is refused, as Windows would open the Start menu or a menu). It also works in Safari, Chrome, Arc, Brave or Edge on this Mac, but only on sites with .fm in their name, and only if the page is still on that site when it types; needs 1Password for Mac with Settings > Developer > Integrate with 1Password CLI, and `brew install --cask 1password-cli`), **Auto LLM** on/off (screenshots go to whichever of the ticked chat apps, ChatGPT, Claude or Grok, the pointer was last over). The setting keys are green while on. `python3 LogiPlugin/add-keypad-page.py --screenconnect --speedybot` adds ScreenConnect and Speedy Bot profiles, so the keypad switches to those keys by itself whenever either app is in front (`--app BUNDLE_ID Name` does it for any app), and `--relayout` brings every Speedy Bot page to the current layout. Paste and Paste-and-send keys also exist in the plugin, for a layout of your own. Without the plugin, give a key the built-in **Run** action with `speedybot://toggle`.

## Install

Download [SpeedyBot.dmg](https://github.com/aidan902/speedy-bot/releases/latest/download/SpeedyBot.dmg), open it, and drag Speedy Bot into Applications. Open it from Applications, not from the disk image.

Or from Terminal:

```bash
curl -fsSL https://github.com/aidan902/speedy-bot/releases/latest/download/install.sh | bash
```

The script checks the download is signed by the right developer and notarized before it installs anything.

Needs macOS 13 or later. Runs on Intel and Apple silicon.

## First run

The first time it opens, Speedy Bot asks which chat app you use and puts up every permission it will need, one after another: **Accessibility** (to press ⌘V and type for you), **Screen Recording** (for the one-press window capture), and your **screenshot folder** and **Documents** folder. A tick means done. Accessibility ends in System Settings, where you switch Speedy Bot on; on a standard account macOS asks for an admin password.

You can come back to that window any time from the menu bar icon > Set Up Permissions…

## Setting up 1Password (optional)

To type logins from 1Password into sessions, once per Mac. The quickest way is one command in Terminal, which does every step below, skips what is done already and installs or updates Speedy Bot too if needed:

```bash
curl -fsSL https://github.com/aidan902/speedy-bot/releases/latest/download/setup-1password.sh | bash
```

It checks that everything it downloads is signed by AgileBits (1Password's maker) before installing it, asks for the Mac's password only to put the command-line tool in /usr/local/bin (Macs with Homebrew skip that), and never reads a login. Add `-s -- --check` after `bash` to see what it would do without changing anything.

Or step by step: menu bar icon > **Set Up 1Password…**. It shows four steps, each with a button that takes you to the right place, and ticks them as they are done.

1. **Install 1Password for Mac** ([download](https://1password.com/downloads/mac)), open it and sign in.
2. **Install 1Password's command-line tool.** On [1Password's download page](https://app-updates.agilebits.com/product_history/CLI2), next to **macOS (.pkg)** at the top, click **universal**. Open the file from Downloads and click through to Install. With Homebrew: `brew install --cask 1password-cli`.
3. **Let the tool talk to 1Password.** In 1Password: Settings > Developer, tick **Integrate with 1Password CLI**. For one-touch approval, also turn on Touch ID under Settings > Security. If 1Password has more than one account on this Mac, choose the one your work logins are in.
4. **Press Test** and approve it when 1Password asks. It should say how many logins it found.

Then click into a ScreenConnect session and press ⌃Space.

To have Enter pressed after the password, choose it under Settings > 1Password passwords > **After the password**: **Don't press Enter** (the default), **Press Enter when I pick with Return** (Return in the panel types the password and then Enter; a click, 1–5 or ⌃Space again types it without), or **Always press Enter**. Enter comes a tenth of a second after the password's last key, and only if the window it went into still has the keyboard. Username alone never gets one, and Windows sign-in screens and admin prompts always do.

If the remote login box is not active (its cursor is not blinking), hold **⇧** while you pick the login (⇧Return, or ⇧-click). Speedy Bot then waits up to 5 seconds for you to click the box in the session and types the password there, with no Enter after it. Only a left click on the remote screen counts: a click on ScreenConnect's toolbar or title bar, on the remote browser's address bar or outside the session, a key, Esc or 5 seconds without a click types nothing.

If the test does not connect: 1Password has to be open and unlocked; if macOS asks to let `op` or Speedy Bot use data from 1Password, click Allow (refused before? System Settings > Privacy & Security > Files & Folders); in 1Password, keep Settings > General > **Keep 1Password in the menu bar** on; then quit 1Password completely, open it again and test once more.

Your logins stay in 1Password on your Mac. Speedy Bot reads them only to type them, and sends them nowhere else.

## Turning things on and off

Speedy Bot has three states: **Off**, **On**, and **Auto**. Auto means it only works while a ScreenConnect session is open, and leaves your Mac alone the rest of the time.

- **The window.** Open Speedy Bot from Applications or the Dock. Off / On / Auto, one round switch per feature (blue is on), and the options under each.
- **The menu bar icon** (a hare). The same switches.
- **Control Center** (macOS 26 or later). Control Center > Edit Controls > add "Speedy Bot" for a one-tap on/off.

Closing the window leaves Speedy Bot working. Quit stops it.

## What changes on your Mac

By default, while a screenshot feature is on:

- Cmd+Shift+3/4/5 put the picture on the **clipboard** instead of saving a file on the Desktop, so the paste is instant.
- The floating thumbnail in the corner is switched off (it delays the screenshot by about five seconds).
- Both settings go back to what you had when you switch the features off or quit Speedy Bot.
- A screenshot on the clipboard also reaches your other Apple devices through Universal Clipboard.
- A screenshot replaces whatever text you had copied. Copy the text again before Cmd+Shift+V.

Tick **Also do my normal screenshot action** to change none of that. Screenshots then save where they always do and the corner thumbnail still pops up. Speedy Bot picks the saved file up instead, which means the paste waits until the file exists: about five seconds while the thumbnail is on. In this mode the clipboard is only borrowed for the paste and what you had copied is put back. macOS may ask once to let Speedy Bot see the folder your screenshots are saved in.

## Limits

- The ChatGPT, Claude and Grok **desktop apps** only, not their websites in a browser.
- Apple's own screenshot shortcuts only, not third-party screenshot tools.
- Typing covers the characters on this Mac's current keyboard layout. If the clipboard has a character the layout cannot type, nothing is typed and Speedy Bot says which character.
- Text longer than 500 characters needs Cmd+Shift+V twice.
- Line breaks inside the text are typed as Shift+Enter: a new line in chats, emails, web forms and PowerShell, where Enter would send or run what is there so far. A Windows command prompt still runs each line. A one-line box (a search box, a user name, the Run box) has no second line, so there the first line break still submits. In Excel, Shift+Enter moves up a row, so paste lists there another way.
- Tabs in text with several lines are typed as four spaces, because a Tab key moves the keyboard on, often to a Send button. One line of text keeps its Tab.
- Return pressed while text is still being typed waits, and is pressed once the text is all there.
- Inside a Windows remote, ordinary paste is Control+V. Cmd+V there is the Windows key.
- Typing stops if you press Esc, hold Cmd/Control/Option, switch away from the session, or the ScreenConnect chat window takes focus.
- Multi Ping needs the remote desktop to be unlocked, with nothing waiting for input: whatever it types goes wherever the remote's keyboard focus is. It opens windows at a fixed pace; tick "Slow remote" for a machine that takes its time.
- Cmd+Space and Cmd+Tab for the session:
  - Where the pointer is when you press the shortcut decides, and that holds until you let go of Cmd. So Cmd+Tab, Tab, Tab is one trip through one machine's app switcher.
  - The session window has to be the one you are working in. The shortcuts stay on your Mac while ScreenConnect's Chat window is in front, while the pointer is over another app's window, a menu or a notification (a frame or overlay that clicks go through, like the border a meeting app draws round a shared window, does not count), while your Mac's own Spotlight is open, and while Speedy Bot's 1Password search is up. They also stay on your Mac once the session in front has ended (its title says Disconnected or Stopped), so Cmd+Tab takes you away from it.
  - A session in full screen has the pointer over it all the time, so both shortcuts go to the remote. To use them on your Mac, push the pointer to the top edge of the screen, which always counts as your Mac (no need to wait for the menu bar), or move it to another display.
  - A key held down counts once on the remote. While the remote's app switcher is open, Q and H do nothing: they would quit or hide ScreenConnect on your Mac.
  - While a password field on your Mac has the keyboard (Secure Input), macOS hides key presses from Speedy Bot and both shortcuts stay on your Mac. The window says so.
  - Cmd has to be pressed as a key, and a moment before Tab or Space, the way fingers do it. A Cmd+Tab sent in one go by a mouse button or a macro tool, or pressed in the very same instant, may stay on your Mac, and then does so for that whole hold of Cmd. When Speedy Bot sees the Tab in time, it goes by the pointer like any other. So does a hold of Cmd that begins while Tab or Space is still down from typing.
  - A hold of Cmd in which a screenshot (Cmd+Shift+3, 4 or 5) is the first thing you start stays on your Mac. So Cmd+Shift+4 followed by Space still picks a window, also with Cmd still held down. If that hold already went to the session (you pressed Cmd+Tab over it first), Tab and Space keep going there. Once you have let go of Cmd, the pointer decides again.
  - On a Windows remote Cmd is the Windows key: Cmd+Tab is Windows+Tab (Task View) and Cmd+Space is Windows+Space (the keyboard language). Alt+Tab there is Option+Tab, with or without Speedy Bot.
  - Only these two shortcuts are passed on. Screenshots (Cmd+Shift+3, 4, 5), Mission Control and the rest stay on your Mac.
  - If a shortcut does not arrive, run `"/Applications/Speedy Bot.app/Contents/MacOS/Speedy Bot" --check-session-keys` in Terminal (Terminal needs the Accessibility permission for it). For a minute it prints what it did with every Cmd+Space and Cmd+Tab you press: where the pointer was and whether the key was handed to the session, or why that hold of Cmd was left to your Mac without asking. Speedy Bot itself leaves the two shortcuts to the check while it runs. With `front` after it, the keys are handed over a second way; `front keep` makes Speedy Bot use that way from then on.

## Update

Speedy Bot updates itself. It checks for a newer version shortly after it opens and a few times a day, downloads it, checks that it is a genuine build (intact signature, same developer, a higher build number, and notarized if the copy you run is), then swaps itself and reopens. The Accessibility permission carries over.

At the bottom of the window you can switch this off, choose whether beta versions count, or press **Check Now**. With automatic updates off, run the install command again or replace the app in Applications.

## Uninstall

```bash
curl -fsSL https://github.com/aidan902/speedy-bot/releases/latest/download/install.sh | bash -s -- --uninstall
```

Or **quit Speedy Bot first**, then drag it to the Trash. Quitting first matters: quitting is what puts your screenshot settings back. Saved screenshots in `SpeedyBot Documentation` are never deleted.

## Building from source

Needs Xcode and [xcodegen](https://github.com/yonaskolb/XcodeGen).

```bash
scripts/build.sh --adhoc
```

That builds a universal Release app into `~/Library/Caches/speedy-bot-build`. Without `--adhoc` it signs with the Developer ID certificate for the team in `project.yml`. Do not build inside an iCloud-synced folder: the sync adds file attributes that make code signing fail, which is why the build goes to `~/Library/Caches`.

`scripts/release.sh "<path to Speedy Bot.app>" --notarize` signs, notarizes and packages a release: a zip, a disk image and `SpeedyBot-update.json`. Attach all three and `scripts/install.sh` to a GitHub release; installed copies find it through the update file. Raise `CURRENT_PROJECT_VERSION` in `project.yml` for every release, because the updater compares build numbers. `scripts/make-icon.swift` regenerates the app icon.

## How it works

- A screenshot sent to the clipboard is a single item of type `public.png`. Speedy Bot polls the clipboard's change counter (it does not read the contents), and when it sees that shape it waits for the trigger, brings the ChatGPT window forward and presses Cmd+V. In "normal screenshot action" mode it watches the screenshot folder for files carrying the system's screenshot tag instead.
- Cmd+Shift+V is a system hotkey that is only registered while ScreenConnect is the front app, so the shortcut keeps its normal meaning everywhere else. The text is sent as real key presses using the current keyboard layout.
- Cmd+Space and Cmd+Tab are taken by macOS before the app in front sees them. While a ScreenConnect session is the front app (and only then), Speedy Bot has two event taps, which is what the Accessibility permission allows. One only hears the modifier keys and changes nothing. The other sees key presses; it is switched on when Cmd goes down and off again when that hold is over (and any shortcut key it sent to the session has been let go), so ordinary typing does not pass through Speedy Bot. When one of the two shortcuts is pressed with the pointer over the session window, that key is taken out of this Mac's key stream and posted to the ScreenConnect app, which sends it on like any other key. Every other key passes through untouched, and nothing is recorded.
- The log (`log show --predicate 'subsystem == "net.fm.speedybot"'`) records what happened, never clipboard contents or lengths.
