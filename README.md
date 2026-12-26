# chatterino-🇨🇳-cypher
A universal [Chatterino](https://github.com/chatterino/chatterino2) plugin that allows users to send and read AES-128-CBC encrypted chat messages
 
> [!CAUTION]
> Use at your own risk:
>
> Writing encrypted in big streamer chats might result in a timeout or chat ban
> (if mods only see chinese gibberish)
>
> **You are responsible for your own actions!**
 
## Main Features
- encrypt and decrypt chat messages
- set global and local password
- password history
- change highlight color of decrypted messages that mention you
- split messages in multiple parts which exceed Chatterino's & Twitch's message limit
 
## Installation
Download the latest `cn-cypher.zip` from [Releases](https://github.com/Hartzic/chatterino-cn-cypher/releases)
 
unzip `cn-cypher.zip` into Chatterino's `Plugins` folder
 
> you can easily find the Plugins folder by going into Chatterino's settings → Plugins → <ins>the Plugins directory</ins>
 
In Chatterino's settings → go to Plugins → Enable plugins → enable `🇨🇳-cypher`
 
## Nightly version (recommended)
>[!IMPORTANT]
> Requires [Chatterino Nightly](https://github.com/chatterino/chatterino2#nightly-build) or a fork based on it 
 
Download the latest `cn-cypher-nightly` [here](https://github.com/Hartzic/chatterino-cn-cypher/releases) and install it
 
### Additional Features:
 
- Emotes: 7TV, BetterTTV, FrankerFaceZ and Twitch, including sub emotes
- Badges: kept on decrypted messages
- Speed: new messages decrypt as soon as they arrive
- Link previews: click 🛈 to show one, or switch to hover mode
- Right-click menu additions
- Translation via MyMemory
- Various bugfixes and performance improvements
 
### Nightly Commands:
 
| Command | Usage |
| --- | --- |
| `/preview mode [click \| hover]` | Choose how link preview images are shown |
| `/preview size [mini \| small \| medium \| large \| extra-large \| number]` | Set the image preview size of click-preview-mode |
| `/emote-channel add <streamer>` | Use that streamer's sub emotes in every chat |
| `/emote-channel remove <streamer>` | Remove that streamer's sub emotes in every chat |
| `/emote-channel list` | Show the added streamers |
| `/translate lang [code]` | Sets the language of right-click **Translate (MyMemory)**, like `en` or `de` (default `en`). Translating sends the message text to MyMemory |
 
 
## Updating
> Backup the data folder if you want to keep passwords
 
delete the old version and install the new one
 
## Commands
| Command | Usage |
| --- | --- |
| `/help cn-cypher` | Shows all commands in chatterino |
| `/e <message>` | Sends an encrypted message and turns decryption on |
| `/decrypt <on \| off>` | Show or hide decrypted messages in this channel |
| `/decrypt limit [1-100000]` | Sets how many of the newest messages are decrypted (default 1000) High values could cause slowdowns |
| `/pw <password>` | Changes your main (global) password |
| `/pwc <password>` | Changes your local (chat) password |
| `/pwc-remove` | Removes the local (chat) password and uses the main (global) password instead |
| `/pw-generate` | Shows a new random generated password (only to you). It is not used until you set it with `/pw <password>` - you can change the length with `/pw-generate [8-64]` (default value: `20`) or add random symbols `/pw-generate [8-64] symbols` |
| `/pw-history-clear` | Deletes all saved old passwords |
| `/split [on \| off]` | Splits `/e` encrypted messages in multiple parts if the chatterino/twitch limit is exceeded |
| `/split <message>` | Splits unencrypted messages in multiple parts if the chatterino/twitch limit is exceeded |
| `/split max [1-12]` | Sets a part limit (default value: `4`) |
| `/highlight-color [#RRGGBBAA \| reset]` | Sets the message highlight color on decrypted messages that mention you |
| `/debug [status \| selftest \| last \| list \| rescan]` | Lists various debug commands for testing purposes |
| `/enccheck` | Shows a 6-character code for the password this channel writes with, without showing the password itself. It shows whether decryption is on in this channel |
 
## How the cypher works
 
cn-cypher uses **AES-128 in CBC mode** with **PKCS7 padding**, keyed by a hash of your password.
 
```text
password ──BLAKE2b-256──> first 16 bytes = key
 
message ──padding──> AES-128-CBC(key, IV) ──> ciphertext
 
IV + ciphertext ──> each byte b becomes the character U+4E00 + b
```
 
### Encryption
 
**1. Key**
 
```text
key = BLAKE2b-256(password)[0..15]
```
 
**2. IV (16 bytes)**
 
A new starting value for every message, so the same text never looks the same twice.
 
```text
seed = counter, random number, a memory address, last chat message's ID and time
IV   = BLAKE2b-256(key + seed + message)[0..15]
```
 
**3. Padding**
 
If `n` bytes are needed to reach a multiple of 16, `n` bytes of value `n` are added. A message that is already a multiple of 16 gets a full extra block.
 
```text
"hello" → 68 65 6c 6c 6f 0b 0b 0b 0b 0b 0b 0b 0b 0b 0b 0b
```
 
**4. CBC chaining**
 
`P` is a plain block and `C` an encrypted one:
 
```text
C0 = IV
Ci = AES_encrypt(key, Pi XOR C(i-1))
```
 
**5. Inside AES**
 
The key is expanded into 11 round keys, and each 16-byte block is treated as a 4×4 grid.
 
| Step | What it does |
| --- | --- |
| Start | XOR with round key 0 |
| Rounds 1–9 | **SubBytes** (swap each byte using a fixed table), **ShiftRows** (rotate the rows), **MixColumns** (mix the 4 bytes of each column), then XOR with the round key |
| Round 10 | The same without MixColumns |
 
**6. Encoding**
 
Each byte of `IV + C1 + C2 + …` becomes the character `U+4E00 + byte`, so `00` is `一`. This is why encrypted messages look like Chinese text.
 
### Decryption
 
1. **Filter:** spaces and Twitch's invisible anti-duplicate character are removed. The rest must be only characters from U+4E00 to U+4EFF, at least 32 of them and a multiple of 16.
2. **Decode:** subtract `0x4E00` from each character. The first 16 bytes are the IV.
3. **Reverse CBC:** `Pi = AES_decrypt(key, Ci) XOR C(i-1)`. AES decryption runs the steps backwards using their inverses.
4. **Check the key:** the last block is decrypted first. Its padding must be valid, otherwise the next saved password is tried.
5. **Check the text:** after removing the padding, the result must be valid UTF-8.
 
The plugin replaces the message **on your screen only**. What Twitch sends and stores stays encrypted.
 
## AI Disclosure
This project was made 99% by Claude because I can't code in lua
> The only thing Claude wrote in the README.md was the technical explanation
 