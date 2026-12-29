# Touch ID

Use the Mac's Touch ID inside Omarchy. All Touch ID integrations are off until you turn them on.

Touch ID prompts appear only while the Omarchy window is in front. If Touch ID is cancelled or unavailable, Omarchy asks for your Omarchy password instead (not your 1Password or Bitwarden password).

## sudo

1. Choose **Setup → Security → Touch ID for sudo** in the Omarchy menu, or run `try-omarchy-touch-id`.
2. Enter your Omarchy password once, then confirm with Touch ID.

After that, `sudo` asks for Touch ID. The same menu can test, re-pair or turn it off.

1Password and Bitwarden share this pairing, so turning it off or re-pairing affects them too. Re-pair after you start a new VM, move the VM to another Mac or macOS account, or change your enrolled fingerprints.

## 1Password

1. Install 1Password (**Install → Service → 1Password**), sign in, and turn on **Settings → Security → Unlock using system authentication**.
2. Choose **Setup → Security → Touch ID for 1Password** (if Touch ID for `sudo` is still off, this sets it up first).

Then use 1Password's fingerprint button to unlock it with the Mac's Touch ID. 1Password still asks for your account password after a restart. See [Touch ID for 1Password](../docs/onepassword-touch-id.md) for the details.

## Bitwarden

1. Install Bitwarden (**Install → Service → Bitwarden**) and sign in.
2. Choose **Setup → Security → Touch ID for Bitwarden** (if Touch ID for `sudo` is still off, this sets it up first).
3. In Bitwarden, turn on **File → Settings → Security → Unlock with system authentication**.

Then use Bitwarden's system authentication button to unlock it with the Mac's Touch ID. The Bitwarden browser extension's **Unlock with biometrics** option also uses Touch ID while the desktop app is running. Bitwarden asks for your master password after a restart unless you turn off **Require master password on app restart**. See [Touch ID for Bitwarden](../docs/bitwarden-touch-id.md) for the details.
