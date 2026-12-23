# Backing up and moving environments

A backup is one `.safarierbackup` file with the environments you choose and everything they use. Import it on another Mac, or on the same one to get environments back.

## Make a backup

- **Environment Manager**: **File → Export Backup…** for all environments, or right-click an environment and choose **Back Up Environment…**. Choose the environments, enter a backup password and save the file.
- **CLI**:

  ```sh
  safarier backup export all.safarierbackup                          # all environments, asks for a password
  safarier backup export shop.safarierbackup --profile Shop --passwords --website-data
  safarier backup export settings.safarierbackup --no-encryption     # without any login details
  ```

  The password is typed in the terminal, or read from a file descriptor for scripts: `--passphrase-fd 3 3<password.txt`. It is never an argument, because every process on the Mac can read those. An existing file is only replaced with `--overwrite`.

The password needs at least 10 characters. **Without it the backup cannot be opened, by anyone.** Several random words are a good choice: whoever has the file can try passwords for as long as they like.

## What it contains

| Content | Encrypted | Not encrypted |
|---|---|---|
| Settings, startup tabs, group and pin | Yes | Yes; addresses are shortened where they may contain a key |
| Bookmarks of the environments, and the shared ones | Yes | Yes; addresses are shortened where they may contain a key |
| Notes, browsing history, tabs of the last session | Yes | No |
| Proxies | Yes, without the password | Server and port only |
| Subscriptions and their nodes | Yes, with address and logins | Name only |
| Custom outbounds | Yes | Type, server, port and method only |
| Extensions: files and stored data | Yes; the data only of environments that are not running | No |
| Userscripts: source and stored values | Yes | No |
| Start page | Yes | Yes; addresses are shortened where they may contain a key |
| Proxy passwords from the Keychain | Only if you turn it on | Never |
| Website data | Only if you turn it on | Never |

Two parts are off until you turn them on:

- **Proxy passwords.** Whoever has the backup and its password can use your proxies. Note that logins inside subscriptions, nodes and custom outbounds are part of every encrypted backup, because the environments cannot work without them.
- **Website data.** Cookies, local storage and IndexedDB. Whoever has the backup and its password is signed in to your accounts, without your password or second factor. These environments must be closed while the backup is made.

Temporary environments are exported with their settings only. They keep no history, bookmarks of their own, script values or website data, so there is none in the backup.

An environment whose proxy, node or outbound lost its login in an unencrypted backup keeps pointing at it. It cannot connect until you complete it, and never connects directly instead. A subscription without its address has to be added again. Add it **before** the import, under the same name, and the imported environments use it.

## Import

**File → Import Backup…**, or:

```sh
safarier backup inspect all.safarierbackup        # what is inside, and what an import would do
safarier backup import all.safarierbackup         # the same, and stops there
safarier backup import all.safarierbackup --yes   # imports
```

The whole file is checked first. Then Safarier shows what it would create, and what already exists:

- **Existing environments are never changed.** Imported ones are new, with new IDs. If a name is taken, the new environment gets the name of a copy.
- A proxy, subscription, group, extension or userscript that is already there in the same form is used instead of a second copy. Something of the same name but with other content is added next to the existing one. An extension with the same name and version counts as the same; the installed files stay.
- A userscript that was on for all environments is only turned on for the imported ones.
- Shared bookmarks are added to those you have. Folders of the same name become one, an address stays once per folder, and nothing is removed.
- The start page belongs to all environments, so an existing one stays unless you ask for the one in the backup (`--start-page`).
- **Into an empty workspace** the backup is restored as it was, with the same IDs. An environment still gets a new ID if this Mac has website data under the old one, and a proxy if the Keychain has a password for it.

An import does everything or nothing. The environments appear last, all at once. If something fails before that, what was written is removed again; if the Mac loses power, that happens the next time Safarier starts.

### Extensions have to be confirmed again

When you turn on an extension, you agree to its permissions for one environment on one Mac. A backup does not contain that agreement, and nothing in the file can stand in for it. Imported extensions are installed and marked for their environments, but stay **off** until you turn on their switch in **Extensions & Userscripts** and confirm the permissions there (`safarier ext enable` on the command line). Their data is already in place then. This also applies when the same extension is confirmed for other environments on this Mac.

Userscripts have no such agreement. The ones that were on are on after the import, and the import lists them by name for each environment before you confirm it. Which other websites a script may contact is asked again.

## What cannot be moved

Safarier uses WebKit's public interfaces where they exist, and copies files of the closed environment where they do not:

| Data | How |
|---|---|
| Cookies | Cookie store of WebKit, on all versions of macOS |
| Local storage | `fetchData` / `restoreData` of WebKit on macOS 26, files on macOS 14 and 15 |
| IndexedDB | Files. WebKit has no interface for it; `fetchData` supports local storage only. |

Not included:

- Cookies without an expiry date and session storage. They end when an environment is closed, on the same Mac too.
- Caches and service workers. Websites create them again.
- Keys that a website has stored as `CryptoKey` objects in IndexedDB. WebKit encrypts them with a key in the Keychain of the old Mac, so such a website may ask you to sign in again.
- Passkeys and passwords in the Keychain, other than the proxy passwords.
- What WebKit has learned for tracking prevention, and its list of websites that require HTTPS.
- Files that a userscript loads with `@require` or `@resource`. They are downloaded again, through the environment's proxy, when the script first runs.

A website can still end a session when it notices a different Mac or address. If the files are not where they are expected, for example after a change in a later version of macOS, the backup contains only what the public interfaces provide, and says so.

`organization.json`, a second copy of groups and pins, is not exported. The import writes a new one.

An environment that is bound to a network interface needs a new choice on another Mac.

## File format

Version 1. All numbers are big-endian.

| Part | Content |
|---|---|
| Magic | `SAFARIER BACKUP` and a line feed, 16 bytes |
| Version | 16-bit number |
| Header | 32-bit length and JSON: empty, or the parameters of the encryption |
| Header checksum | SHA-256 of everything before it |
| Key check | Only when encrypted: HMAC-SHA-256 of everything before the checksum. Tells a wrong password from a damaged file. |
| Body | The payload, in encrypted chunks or as it is |

The payload is a 32-bit length, the manifest (JSON) of that length, its SHA-256, and then the content of all entries without gaps. The manifest lists path, size and SHA-256 of each entry.

Encryption uses CommonCrypto and CryptoKit:

- The password, in Unicode form NFC and UTF-8, and a random 32-byte salt go through PBKDF2-HMAC-SHA512 with 1,000,000 iterations. Count and salt are in the header.
- HKDF-SHA256 with the same salt derives one key for the chunks (`safarier backup 1: chunks`) and one for the key check (`safarier backup 1: header`).
- Each chunk of 256 KiB is sealed with AES-256-GCM. The nonce is a 32-bit number, 1 for the last chunk and 0 for the others, and the 64-bit index of the chunk. The SHA-256 of everything before the header checksum is authenticated with each chunk. Chunks that were changed, moved, repeated, removed or cut off do not open.

The size of the file is visible to everybody. Names and number of the entries are not.

For later versions: a reader refuses a higher format version, and a manifest that names a feature in `requiredFeatures` it does not know. Fields and folders it does not know are ignored and reported. A new field of an environment, proxy or subscription stays out of unencrypted backups until it is added to the lists in `CredentialFilter`; a test fails until somebody has decided.
