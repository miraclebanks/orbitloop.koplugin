# OrbitLoop

**Loop your books between your KOReader library and [BookOrbit](https://github.com/bookorbit/bookorbit), both ways.**

- **KOReader → BookOrbit:** books in your KOReader library that BookOrbit doesn't have are uploaded.
- **BookOrbit → KOReader:** books in a BookOrbit collection you choose that aren't in your KOReader library are downloaded.

Add a book on either side and it shows up on the other at the next loop, whether you tap **Loop now** or let it run on a schedule.

Books are matched by KOReader's file fingerprint (the same partial-MD5 BookOrbit uses), so nothing that already exists on both sides is sent again. Before uploading, OrbitLoop also searches BookOrbit by title and holds back books that look like a copy of one already in your library (another edition or download). Those are listed in the report instead of becoming duplicates.

Reading progress, highlights, ratings and statuses are handled by the official BookOrbit plugin. Use both together.

> The pictures in this README are drawn from OrbitLoop's real menus (`tools/render_screens.py` builds each menu with the plugin's own code), styled like KOReader on an e-reader. Fonts and spacing on your device will look a little different.

## Contents

- [Install](#install)
- [Set up, step by step](#set-up-step-by-step)
- [The OrbitLoop menu](#the-orbitloop-menu)
- [What to loop](#what-to-loop)
- [When to loop](#when-to-loop) (including the [schedule table](#schedule-values))
- [Folders](#folders)
- [Account](#account)
- [Clean-up](#clean-up)
- [What happens to each book](#what-happens-to-each-book)
- [Troubleshooting](#troubleshooting)
- [Requirements](#requirements) · [Development](#development) · [License](#license)

## Install

**With Storefront (recommended):** open **Tools → Storefront**, search for `orbitloop` and install. Storefront also tells you when an update is out, and updates it for you.

**Manually:**

1. Download `orbitloop.koplugin.zip` from the [latest release](../../releases/latest).
2. Unzip it. You get one folder, `orbitloop.koplugin`.
3. Copy that folder into `koreader/plugins/` on your device, so the path is `koreader/plugins/orbitloop.koplugin/main.lua`. (A common mistake is an extra folder level, like `orbitloop.koplugin/orbitloop.koplugin/main.lua`. KOReader won't see that.)
4. Restart KOReader. OrbitLoop appears under **Tools** (the ⚒ tab).

## Set up, step by step

You need a BookOrbit server, your KOReader login for it, and (to send books up) an API key. Setup takes about five minutes.

### 1. Sign in

Open **Tools → OrbitLoop → Account → Server & login**.

- **Already signed in to the official BookOrbit plugin?** OrbitLoop uses that login automatically, and the row says *using BookOrbit plugin*. Skip to step 2.
- **Otherwise** enter:
  - **Server:** your BookOrbit address, for example `https://books.example.com`.
  - **Username** and **password:** your KOReader login from BookOrbit → **Settings → KOReader** (not necessarily your web login).

![Account menu](docs/screenshots/14-account.png)

### 2. Add an API key

The KOReader login can only read, so sending books *to* BookOrbit needs an API key.

1. In BookOrbit on a computer or phone, go to **Settings → Account → API keys** and create a key with **write access**. If you want OrbitLoop to fix book details in BookOrbit (see [Same book on both sides](#same-book-on-both-sides)), allow editing metadata too.
2. Get the key onto your device, either way:
   - **Paste it:** **Account → API key for uploads**. Long-press the text box and tap **Paste**. (On Android devices like Boox, KOReader shares the system clipboard.)
   - **Skip the typing, use a key file:** see below.

#### Using a key file

Make a plain text file called `orbitloop-key.txt` with the key on the first line:

```
bo_your_api_key_here
```

Put it in the `koreader` folder or the `Download` folder on the device. A USB cable, BooxDrop/Send2Boox, or a browser download all work. OrbitLoop picks it up when KOReader starts, before each loop, or when you tap **Account → Load key from a file**. Then it **deletes the file** so the key isn't left lying around.

To set up the whole login at once, add one setting per line:

```
server = https://your-bookorbit-server
username = your KOReader username
password = your KOReader password
api_key = bo_your_api_key_here
```

The password is saved as a hash, the same way the login screen saves it. Lines starting with `#` are ignored.

### 3. Choose what to loop

Open **What to loop** and set at least these two:

- **Into KOReader from:** the BookOrbit collection whose books should come to this device, for example a collection called "On my Boox". *Whole library* works too, but brings over everything.
- **Into BookOrbit library:** the library that new books from this device go into.

The other rows are explained under [What to loop](#what-to-loop).

### 4. Choose when to loop

Open **When to loop** and pick a schedule, events (start, wake, Wi-Fi), or both. You can also leave everything off and only loop when you tap **Loop now**. See [When to loop](#when-to-loop).

### 5. Loop

Tap **Loop now**. The first loop is the slowest, because OrbitLoop fingerprints every book once. While it works it shows what it's doing and roughly how long is left:

![Progress message with a time estimate](docs/screenshots/17-progress.png)

When it's done you get a short report: what came in, what went up, what's waiting, and anything that went wrong, in plain language.

## The OrbitLoop menu

**Tools → OrbitLoop**. Rows with ▸ open a list of choices, and the current choice is shown on the row itself.

![OrbitLoop main menu](docs/screenshots/01-main-menu.png)

| Row | What it's for |
|---|---|
| Loop now (last: …) | Runs a loop right now, with progress and a report. Shows when the last loop ran. |
| What to loop ▸ | Which collection and library, unfinished-only, matching, file types, ask before uploading |
| When to loop ▸ | Events and the schedule. The row summarises your choice, for example *daily at 8:00 AM, 9:00 PM; on Wi-Fi*. |
| Folders ▸ | Where your KOReader books are, and where downloads go |
| Account ▸ | Server & login, API key, load key from a file |
| Clean-up ▸ | Remove duplicate copies, forget upload history |

## What to loop

![What to loop menu](docs/screenshots/02-what-to-loop.png)

| Setting | Choices | Default | What it does |
|---|---|---|---|
| Into KOReader from | Off, Whole library, or any of your collections | Off | Books in this collection come to KOReader. Off stops downloads. |
| Into BookOrbit library | Don't upload, or any of your libraries | Not chosen | New books from this device are uploaded here. Needs an API key. |
| Only unfinished books ▸ | Off, Into KOReader, Into BookOrbit, Both | Off | Leaves finished books where they are (see below) |
| Same book on both sides ▸ | Leave both, Match BookOrbit, Match this device, Merge | Leave both | What to do when both sides have the same book as different files (see below) |
| File types | Any list, for example `epub, pdf` | `epub` | Which files are looped. Tap to type a list. |
| Ask before uploading ▸ | Yes, No | Yes | With Yes, Loop now shows the list of books before uploading, and automatic loops leave new books waiting for you. With No, uploads happen without asking. |

### Only unfinished books

![Only unfinished books choices](docs/screenshots/03-only-unfinished.png)

| Choice | Into KOReader | Into BookOrbit |
|---|---|---|
| Off | Every book in the collection | Every new book on the device |
| Into KOReader | Only books marked **unread** or **reading** in BookOrbit | Every new book on the device |
| Into BookOrbit | Every book in the collection | Books you've **finished** in KOReader (marked finished, or read to the end) stay on the device |
| Both | Only unread or reading books | Finished books stay on the device |

Books already on both sides aren't touched either way.

### Same book on both sides

Sometimes your device and BookOrbit have the same book as different files, with different titles, authors or series.

![Same book on both sides choices](docs/screenshots/04-same-book.png)

| Choice | What it does |
|---|---|
| Leave both as they are (default) | Nothing changes |
| Match BookOrbit | Renames the book on your device to BookOrbit's title and author (`Title - Author.epub`) |
| Match this device | Updates BookOrbit's title, authors and series to what your device has |
| Merge the best of both | Uses BookOrbit's details unless they look like a file name (underscores, `.epub`, all lowercase), fills in anything missing on either side (like a series only one side knows), then updates both |

- Renaming works like renaming in KOReader's file browser, so reading progress, history and collections follow the book. The book you have open is never renamed.
- OrbitLoop never blanks out a detail. It only fills in or replaces a value with a real one.
- Updating BookOrbit needs an API key with permission to edit metadata.

### Ask before uploading

![Ask before uploading choices](docs/screenshots/05-ask-before.png)

## When to loop

Automatic loops run on their own: on events, on a schedule, or both. They run **in the background**, so you can keep browsing and reading while they work.

![When to loop, daily with two times](docs/screenshots/06-when-daily.png)

**Also loop when** (tick any):

| Event | When it runs |
|---|---|
| KOReader starts | About 20 seconds after KOReader opens |
| The device wakes up | A few seconds after the device wakes from sleep |
| Wi-Fi connects | Right after Wi-Fi comes on |

Wake and Wi-Fi loops run at most once every 5 minutes, so switching apps doesn't set off a flood of loops.

**How often** is the schedule. Tap it to pick a value:

![How often choices](docs/screenshots/07-how-often.png)

### Schedule values

| How often | Extra rows shown | When it runs | Example |
|---|---|---|---|
| Off | none | Never on a schedule. Events and Loop now still work. | |
| Every hour | none | 1 hour after the last loop finished, any loop (scheduled, event or Loop now) | Last loop 2:10 PM → next about 3:10 PM |
| Every 6 hours | none | 6 hours after the last loop | Last loop 8:00 AM → next 2:00 PM |
| Every 12 hours | none | 12 hours after the last loop | Last loop 9:00 PM → next 9:00 AM |
| Daily | Times | Every day at each time you set | 8:00 AM and 9:00 PM → twice a day |
| Weekly | Times, Days | On each chosen weekday, at each time | Sun and Wed at 9:00 PM → twice a week |
| Monthly | Times, Day of month | Once a month on that day, at each time | Last day at 9:00 PM → Jan 31, Feb 28 (29 in leap years), Mar 31… |

The hour choices count from the **last loop**, so a Loop now pushes the next scheduled one back. Daily, weekly and monthly run at **clock times**, whatever else happened that day.

### Times

Shown for Daily, Weekly and Monthly. You can have as many times as you like.

![Times list](docs/screenshots/08-times.png)

| To… | Do this |
|---|---|
| Add a time | Tap **+ Add a time** and pick the hour and minute |
| Change a time | Tap it and pick a new hour and minute |
| Remove a time | Hold it (long-press). The last time can't be removed. Set How often to Off instead. |

Times use KOReader's time picker, and show in 12- or 24-hour format to match KOReader's clock setting (**Settings → Time and date → 12-hour clock**).

![Time picker](docs/screenshots/16-time-picker.png)

### Days (weekly)

![When to loop, weekly](docs/screenshots/09-when-weekly.png)

![Days list](docs/screenshots/10-days.png)

| Row | What it does |
|---|---|
| Every day / Weekdays / Weekends | Shortcuts that set the days in one tap |
| Sunday … Saturday | Tick or untick single days. At least one day always stays ticked. |

The **Days** row sums up your choice: *every day*, *weekdays*, *weekends*, one full name like *Sunday*, or a short list like *Sun, Wed*.

### Day of month (monthly)

![When to loop, monthly](docs/screenshots/11-when-monthly.png)

![Day of month list](docs/screenshots/12-day-of-month.png)

Pick the **1st to the 28th**, or **Last day of the month**. Days 29 to 31 aren't offered because some months don't have them; use **Last day** for "end of the month", and it follows each month's real length, including leap years.

### Next loop and last loop

The bottom of **When to loop** shows when the next scheduled loop will run (for example *Next loop: tomorrow, 9:00 PM*) and when the last one ran. It updates as soon as you change anything.

### How automatic loops behave

- **Wi-Fi only.** Automatic loops only run when Wi-Fi is already on. They never turn Wi-Fi on themselves.
- **Sleeping devices.** An e-reader can't wake itself up. If it's asleep (or offline) at loop time, the missed loop runs **once** when it wakes or Wi-Fi comes back. You never get a pile of catch-up loops.
- **Changing the schedule doesn't set off a loop.** Only the next real time does.
- **No questions.** Automatic loops never pop up a question. With *Ask before uploading* on, new books wait and go up the next time you tap **Loop now**.
- **Quiet.** Automatic loops only show a message when something moved, is waiting, or went wrong.
- **One at a time.** Tapping Loop now while an automatic loop is running just tells you it's already running.
- **Safe after a crash.** If KOReader closes or is force-closed while a loop is running, the next start skips its automatic loop and tells you, so a stuck loop can never lock you out.
- **Quick after the first time.** OrbitLoop remembers fingerprints and which titles BookOrbit has, so later loops only check what's new. Automatic loops re-check a title with BookOrbit once a week, and Loop now always checks again before uploading.

If you used a schedule before version 1.6, it moved over as-is: *once a day* became **Daily** at the time of your last loop, *once a week* became **Weekly** on that weekday and time, and the hour choices stayed the same.

## Folders

![Folders menu](docs/screenshots/13-folders.png)

| Setting | Choices | Default | What it does |
|---|---|---|---|
| KOReader library folders | Any folders, one per line | KOReader's home folder | Books in these folders (and their subfolders) are your KOReader library. They go to BookOrbit if it doesn't have them. |
| Save downloads in | Any folder, or empty for the home folder | KOReader's home folder | Where books from BookOrbit are saved |
| Download folders ▸ | None, Author folders | None | **None** puts every book straight into the download folder as `Title - Author.epub`. **Author folders** uses `Author/Title.epub`. |

- If a file name is already taken, OrbitLoop adds a number (`Title - Author (2).epub`) instead of replacing anything.
- OrbitLoop remembers each book it brought in by its fingerprint, so those books are never sent back up, even though they sit right next to your own books.
- Before version 1.6.1, downloads went into a `BookOrbit` folder with a subfolder per author. The first loop after updating moves those books into your home folder (reading progress, history and collections move with them) and removes the empty folders. If you've set your own download folder, or picked Author folders, nothing is moved.

## Account

See [Sign in](#1-sign-in) and [Add an API key](#2-add-an-api-key).

| Row | What it does |
|---|---|
| Server & login | Your server address and KOReader login, or *using BookOrbit plugin* when the official plugin is signed in |
| API key for uploads | Shows *set* or *not set*. Tap to paste a key. |
| Load key from a file | Loads `orbitloop-key.txt` right now, or explains how to make one |

## Clean-up

![Clean-up menu](docs/screenshots/15-clean-up.png)

| Row | What it does |
|---|---|
| Remove duplicate copies | Finds books OrbitLoop brought in that you already have under the same title, shows you the list, and deletes only those extra copies. Your originals stay, and OrbitLoop won't download those books again. Titles come from KOReader's book info when available, and file names otherwise. |
| Forget upload history | Forgets which books were already uploaded or checked, so a book you deleted from BookOrbit can go up again |

## What happens to each book

| In KOReader | In BookOrbit | OrbitLoop |
|---|---|---|
| Same file | Same file | Nothing to do |
| No | In your loop collection | Brings it into KOReader |
| Yes, as a different file with the same title | In your loop collection | Skips it, so you don't get a second copy |
| Yes | No book with that title | Sends it to BookOrbit (after you confirm, if Ask before uploading is on) |
| Yes | Different file, same title | Leaves it alone, since BookOrbit already has that book |

Books OrbitLoop brought into KOReader are never sent back up.

## Troubleshooting

| Problem | What to do |
|---|---|
| KOReader freezes or won't open after updating | Turn Wi-Fi off, then open KOReader (automatic loops need Wi-Fi, so none will start). Update OrbitLoop from Storefront, then turn Wi-Fi back on. |
| "Sign in first" | Set **Account → Server & login**, or sign in with the official BookOrbit plugin |
| "To send books to BookOrbit, add an API key" | Add a key under **Account** (paste or key file) |
| BookOrbit "wouldn't take the upload" | Give the API key write access and permission to upload to the chosen library |
| Books didn't come over | Check **Into KOReader from**, and **Only unfinished books** (finished books stay in BookOrbit when it's on) |
| Books didn't go up | Check **Into BookOrbit library**, the API key, **Ask before uploading** (automatic loops leave books waiting), and **Only unfinished books** |
| Duplicate copies on the device | **Clean-up → Remove duplicate copies** |
| Books land in a folder you don't want | **Folders → Save downloads in** (empty = home folder) and **Download folders → None** |
| A scheduled loop didn't run on time | The device was probably asleep or offline. It runs once when the device wakes or Wi-Fi comes back. Check **Next loop** under When to loop. |

## Requirements

- A BookOrbit server (3.x) with KOReader sync credentials.
- An API key with write access and upload permission on the target library (only for sending books to BookOrbit).

## Development

`tests/test_sync.py` runs OrbitLoop against a fake BookOrbit server with KOReader's modules stubbed. It covers syncing, background loops, the schedule math (every time, weekday and month combination, leap years, catch-up), the menus and settings migration:

```
pip install lupa
python tests/test_sync.py
```

`tools/render_screens.py` redraws the pictures in `docs/screenshots/` from the plugin's real menus:

```
pip install lupa pillow
python tools/render_screens.py
```

Publishing a GitHub release (tag like `v1.6.0`) runs the tests, checks that `_meta.lua` and `main.lua` both carry that version, then builds `orbitloop.koplugin.zip` and attaches it. That zip is what Storefront installs.

## License

MIT
