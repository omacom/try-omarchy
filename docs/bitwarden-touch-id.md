# Touch ID for Bitwarden in the guest

This opt-in integration unlocks Bitwarden for Linux using Touch ID on the Mac. Bitwarden continues to manage the vault and keyring in the guest. It does not forward credentials to the Mac or create a separate secret store.

## Requirements and setup

The `try-omarchy` package ships the shared polkit Touch ID agent, its password dialog, Bitwarden's polkit action policy template and the `try-omarchy-bitwarden-touch-id@.service` unit. The unit stays off until you enable it.

1. Install Bitwarden (**Install > Service > Bitwarden**) and sign in.
2. Choose **Setup > Security > Touch ID for Bitwarden** in the Omarchy menu, or run:

   ```sh
   try-omarchy-bitwarden-touch-id enable
   ```

   If Touch ID is not paired yet, this runs `try-omarchy-touch-id enable` first.
3. In Bitwarden, turn on **File > Settings > Security > Unlock with system authentication**.

If `com.bitwarden.Bitwarden.unlock` is not yet registered by the installed Bitwarden package, `try-omarchy-bitwarden-touch-id enable` installs Bitwarden's `auth_self` polkit action policy to `/etc/polkit-1/actions/com.bitwarden.Bitwarden.policy` and reloads polkit if running. By default, Bitwarden requires the master password after a reboot or app restart unless **Require master password on app restart** is turned off in Bitwarden.

Then lock Bitwarden and use its system authentication button. Focus the VM while approving the Mac's **Unlock Bitwarden in the focused Try Omarchy guest** prompt. Bitwarden's browser extension biometric unlock routes through the running desktop process (`/opt/Bitwarden/bitwarden-app`) and uses the same polkit action; Bitwarden's SSH agent uses Touch ID to unlock a locked vault and its own in-app dialog for per-request sign approval. If Touch ID is denied or unavailable, a guest password dialog uses the standard polkit PAM session. The Bitwarden master-password option remains available.

The fallback asks for the guest Linux user's password, not the Bitwarden master password. It follows the guest's normal PAM lockout policy. Check the guest's authentication journal and `faillock --user "$USER"` before retrying repeatedly; this integration does not disable or bypass password lockouts.

Disable it from the same menu row, or without changing PAM or deleting the Touch ID enrollment:

```sh
try-omarchy-bitwarden-touch-id disable
```

Disabling removes `/etc/polkit-1/actions/com.bitwarden.Bitwarden.policy` only if it still matches the shipped template. Package updates replace the agent like any other file in the package; the enabled unit stays enabled.

## Authorization boundary

A root-owned agent registers with polkit for the main, installed Bitwarden process (`/opt/Bitwarden/bitwarden-app`) belonging to the configured guest account. It does not replace the session-wide agent. Executable ownership, permissions, process start time, UID, and the active local display session are checked. The installed executable and its parent directories must be root-owned and not group/other-writable.

Only `BeginAuthentication` from the current system-bus owner of polkit is accepted. Only `com.bitwarden.Bitwarden.unlock` with the exact guest-user identity can request Touch ID. Other authentication requests for that process use the normal PAM password path in an unprivileged GTK dialog. Other processes remain with their existing desktop authentication agents.

The Mac signs a versioned, nonce-bearing request with the dedicated `bitwarden-unlock` operation, service, and matching user identities. The guest verifies the pinned key, signature, request binding, and expiry, then rechecks process, session, and cancellation before responding to polkit's original cookie. The cookie is not sent to the Mac. Passwords are handled only by the unprivileged dialog and the standard polkit authentication helper; a successful dialog exit cannot itself create an authorization response.

A nonblocking exclusive lock serializes requests on the shared authentication port. Contention uses password fallback. Closing or disabling the agent removes its process registrations; the desktop agent remains intact. No blanket `YES` polkit rules or shared PAM changes are installed.

This is a root-trusting VM design: a compromised root user can change the guest's authentication policy. Touch ID approval does not attest the guest application or make a compromised guest trustworthy.
