# Security

Meeting Recorder records audio locally and has no network code. Only the latest `main` is
supported.

Report vulnerabilities or privacy problems through the repository's
private **Report a vulnerability** option under Security advisories. If that option is not
available, open an issue **without sensitive details**. Do not attach private recordings.

Recordings are plain, unencrypted WAV files, stored by default in
`~/Documents/MeetingListener/recordings`. The app itself makes no network connections and
uploads nothing. If enabled, iCloud **Desktop & Documents** or other sync tools may copy this
folder off your Mac. Choose `--output-dir` outside synced folders if that matters. Protect and
delete recordings as you would any sensitive file. macOS controls access through **Screen &
System Audio Recording** and **Microphone** permissions. The app is ad-hoc signed and not
notarized; permissions may need to be granted again after a rebuild.

Get participants' agreement before recording and follow applicable rules. This is not legal
advice.
