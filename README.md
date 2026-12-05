# OrbitLoop

**Loop your books between your KOReader library and [BookOrbit](https://github.com/bookorbit/bookorbit), both ways.**

- **KOReader → BookOrbit:** books in your KOReader library that BookOrbit doesn't have are uploaded.
- **BookOrbit → KOReader:** books in a BookOrbit collection you choose that aren't in your KOReader library are downloaded.

Add a book on either side and it shows up on the other at the next loop.

Books are matched by KOReader's file fingerprint (the same partial-MD5 BookOrbit uses), so nothing that already exists on both sides is sent again. Before uploading, OrbitLoop also searches BookOrbit by title and holds back books that look like a copy of one already in your library (another edition or download). Those are listed in the report instead of becoming duplicates.

Reading progress, highlights, ratings and statuses are handled by the official BookOrbit plugin. Use both together.

## Install

**With Storefront:** open Tools → Storefront, search for "orbitloop" and install. Storefront also lets you know when an update is out.

**Manually:** download `orbitloop.koplugin.zip` from the [latest release](../../releases/latest), unzip it, copy the `orbitloop.koplugin` folder into `koreader/plugins/`, and restart KOReader.

## Set up

Open **Tools → OrbitLoop**:

1. **Server & login:** if you're signed in to the official BookOrbit plugin, its login is used automatically. Otherwise enter your server address and your KOReader username and password (BookOrbit → Settings → KOReader).
2. **API key:** create one in BookOrbit under **Settings → Account → API keys** with write access, and paste it in. Sending books to BookOrbit needs it because the KOReader login can only read.
3. **Into BookOrbit library:** the library new KOReader books go into.
4. **Into KOReader from:** the collection that loops into KOReader (for example "On my Boox"). "Whole library" works too, but brings over everything.
5. Tap **Loop now**. While it works it shows what it's doing and roughly how long is left.

### Skip the typing: use a key file

Typing a long API key on an e-reader is painful. Instead, make a plain text file called `orbitloop-key.txt` with the key on the first line:

```
bo_your_api_key_here
```

Put it in the `koreader` folder or the `Download` folder on the device by USB cable, BooxDrop/Send2Boox, or a browser download. OrbitLoop picks it up when KOReader starts, before each loop, or when you tap **Tools → OrbitLoop → Load key from a file**. Then it **deletes the file** so the key isn't left lying around.

To set up the whole login at once, add one setting per line:

```
server = https://your-bookorbit-server
username = your KOReader username
password = your KOReader password
api_key = bo_your_api_key_here
```

The password is saved as a hash, the same way the login screen saves it.

Optional: KOReader library folders (default: KOReader's home folder), download folder (default: `BookOrbit` inside the home folder), file types (default: `epub`) and ask before uploading (on by default).

## Only unfinished books

**Tools → OrbitLoop → Only unfinished books** has two switches:

| Switch | What it does |
|---|---|
| Into KOReader | Only books marked unread or reading in BookOrbit come over. Finished books stay in BookOrbit. |
| Into BookOrbit | Books you've finished in KOReader (marked finished, or read to the end) stay on the device instead of being uploaded. |

Books already on both sides aren't touched either way.

## Automatic loop

**Tools → OrbitLoop → Automatic loop** runs OrbitLoop for you. Turn on any mix of:

| Option | When it runs |
|---|---|
| When KOReader starts | About 20 seconds after KOReader opens |
| When the device wakes up | A few seconds after the device wakes from sleep |
| When Wi-Fi connects | Right after Wi-Fi comes on |
| On a schedule | Every hour, every 6 hours, every 12 hours, once a day or once a week |

- Automatic loops run in the background, so you can keep browsing and reading while they work. Tapping **Loop now** during one just tells you it's already running.
- If KOReader closes or is force-closed while a loop is running, the next start skips its automatic loop and tells you, so a stuck loop can never lock you out.
- OrbitLoop remembers what it has already checked, so after the first loop the automatic ones are quick.
- Automatic loops only run when Wi-Fi is already on. They never turn Wi-Fi on themselves.
- A scheduled loop that's due while the device is asleep or offline runs as soon as it wakes up or Wi-Fi comes back.
- Wake and Wi-Fi loops run at most once every 5 minutes, so switching apps doesn't trigger a flood of loops.
- Automatic loops never ask questions. With "Ask before uploading" on (the default), books waiting to go to BookOrbit are listed and go up the next time you tap **Loop now**. Turn it off to let automatic loops upload too.
- Automatic loops only show a message when something moved, is waiting, or went wrong.

## What happens to each book

| In KOReader | In BookOrbit | OrbitLoop |
|---|---|---|
| Same file | Same file | Nothing to do |
| No | In your loop collection | Brings it into KOReader |
| Yes, as a different file with the same title | In your loop collection | Skips it, so you don't get a second copy |
| Yes | No book with that title | Sends it to BookOrbit (after you confirm) |
| Yes | Different file, same title | Leaves it alone, since BookOrbit already has that book |

Books OrbitLoop brought into KOReader are never sent back up.

## When the same book is on both sides

Sometimes your device and BookOrbit have the same book as different files, with different titles, authors or series. **Tools → OrbitLoop → When the same book is on both sides** decides what happens:

| Option | What it does |
|---|---|
| Leave both as they are (default) | Nothing changes |
| Match BookOrbit | Renames the book on your device to BookOrbit's title and author (`Title - Author.epub`) |
| Match this device | Updates BookOrbit's title, authors and series to what your device has |
| Merge the best of both | Uses BookOrbit's details unless they look like a file name (underscores, `.epub`, all lowercase), fills in anything missing on either side (like a series only one side knows), then updates both |

- Renaming works like renaming in KOReader's file browser, so reading progress, history and collections follow the book. The book you have open is never renamed.
- OrbitLoop never blanks out a detail. It only fills in or replaces a value with a real one.
- Updating BookOrbit needs an API key with permission to edit metadata.

**Remove duplicate copies** (Tools → OrbitLoop) finds books in OrbitLoop's download folder that you already have elsewhere under the same title, shows you the list, and deletes only those extra copies. Your originals stay, and OrbitLoop won't download those books again. Titles are matched using KOReader's book info when available, and file names otherwise. "Forget upload history" lets a book you deleted from BookOrbit go up again.

## Requirements

- A BookOrbit server (3.x) with KOReader sync credentials.
- An API key with write access and upload permission on the target library.

## Development

`tests/test_sync.py` runs OrbitLoop against a fake BookOrbit server with KOReader's modules stubbed:

```
pip install lupa
python tests/test_sync.py
```

Publishing a GitHub release (tag like `v1.0.1`) builds `orbitloop.koplugin.zip` and attaches it; that zip is what Storefront installs. Bump `version` in `_meta.lua` first.

## License

MIT
