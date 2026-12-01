# OrbitLoop

**Loop your books between your KOReader library and [BookOrbit](https://github.com/bookorbit/bookorbit), both ways.**

- **KOReader → BookOrbit:** books in your KOReader library that BookOrbit doesn't have are uploaded.
- **BookOrbit → KOReader:** books in a BookOrbit collection you choose that aren't in your KOReader library are downloaded.

Add a book on either side and it shows up on the other at the next loop.

Books are matched by KOReader's file fingerprint (the same partial-MD5 BookOrbit uses), so nothing that already exists on both sides is sent again. Before uploading, OrbitLoop also searches BookOrbit by title and holds back books that look like a copy of one already in your library (another edition or download). Those are listed in the report instead of becoming duplicates.

Reading progress, highlights, ratings and statuses are handled by the official BookOrbit plugin. Use both together.

## Install

**With Storefront:** search for "orbitloop" and install.

**Manually:** download `orbitloop.koplugin.zip` from the [latest release](../../releases/latest), unzip it, copy the `orbitloop.koplugin` folder into `koreader/plugins/`, and restart KOReader.

## Set up

Open **Tools → OrbitLoop**:

1. **Server & login:** if you're signed in to the official BookOrbit plugin, its login is used automatically. Otherwise enter your server address and your KOReader username and password (BookOrbit → Settings → KOReader).
2. **API key:** create one in BookOrbit under **Settings → Account → API keys** with write access, and paste it in. Sending books to BookOrbit needs it because the KOReader login can only read.
3. **Into BookOrbit library:** the library new KOReader books go into.
4. **Into KOReader from:** the collection that loops into KOReader (for example "On my Boox"). "Whole library" works too, but brings over everything.
5. Tap **Loop now**.

Optional: KOReader library folders (default: KOReader's home folder), download folder (default: `BookOrbit` inside the home folder), file types (default: `epub`), ask before uploading (on by default), and loop when KOReader starts.

## What happens to each book

| In KOReader | In BookOrbit | OrbitLoop |
|---|---|---|
| Same file | Same file | Nothing to do |
| No | In your loop collection | Brings it into KOReader |
| Yes | No book with that title | Sends it to BookOrbit (after you confirm) |
| Yes | Different file, same title | Holds it back and lists it as a possible duplicate |

Books OrbitLoop brought into KOReader are never sent back up. "Forget upload history" lets a book you deleted from BookOrbit go up again.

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
