# Connecting BackupPC to Google Drive

This guide takes you from nothing to a tested login. You need no experience with Google Cloud. It costs nothing.

You will create a small Google "app" that only you use. BackupPC signs in through it, so nobody else's service is involved.

Google changes its console often. The steps were checked against Google's help pages on 2026-12-29. If a button has moved, see
[Google's own instructions](https://support.google.com/cloud/answer/15544987).

**In short:** create a Personal app (steps 1 and 3 to 6), enable the Drive API (step 2), then run `BackupPC_gdriveAuth setup --write <host>` (step 7).

## 1. Create a project

A project is the container for your app.

1. Open <https://console.cloud.google.com/> and sign in with the Google account **whose Drive you want to back up**.
2. Create a new project, with a name such as `backuppc`.

Use a new project even if you have others: the recommended app type cannot be chosen in a project that already has an app.

## 2. Enable the Google Drive API

1. Open <https://console.cloud.google.com/apis/library/drive.googleapis.com>.
2. Check that your project is selected at the top, then click **Enable**.

Without this, sign-in works, but every request fails with "the Google Drive API is not enabled".

## 3. Choose the app type

| Type | Who can use it | Login expires? | Use it when |
|---|---|---|---|
| **Personal** (recommended) | Only the account that created it | No fixed limit | You back up your own Drive |
| External | Anyone, or a list of test users | After 7 days while in "Testing" | One app must serve several Google accounts |
| Internal | People in your organization | No fixed limit | You have Google Workspace |

The Personal type cannot be changed later, and an existing app cannot become Personal. To back up several accounts, either create a Personal app
in each one, or use one External app.

For a Personal app, open <https://console.cloud.google.com/auth/overview/personal> with your new project selected, and continue with step 6.

For the other types, open <https://console.cloud.google.com/auth/overview>, click **Get started**, and fill in the app name, your email address and the
audience. Then do steps 4 to 6.

## 4. Permissions

BackupPC uses two separate logins, and asks for these itself when you sign in:

| Login | Google's name | What it allows |
|---|---|---|
| Backup | `drive.readonly` | Reading all of your Drive. It can change nothing |
| Restore | `drive` | Reading, changing and deleting anything in your Drive |

They are separate so that a fault in a backup can never damage your Drive. If you never want BackupPC to write to Drive, create only the backup login
(`--backup-only`). You can still download files from a backup and upload them yourself.

Google applies a login to the whole account. It cannot be limited to one folder.

For an External app, add both permissions under **Data Access**, **Add or remove scopes**.

## 5. App status (External apps only)

A new External app is in **Testing**. In that state:

- Only accounts listed under **Audience**, **Test users** can sign in, so add yours.
- **Every login stops working after 7 days.** BackupPC then reports "the saved login has expired or was revoked".

To avoid that, publish the app under **Audience**. Google then shows a warning about an unverified app when you sign in, which is expected for an app of your own.

Personal and Internal apps have no such status, and need nothing here.

## 6. Create the client

1. Choose the type **Desktop app**. For External and Internal apps this is under **Clients**, **Create client**.
2. Give it a name, such as `BackupPC`, accept the terms if asked, and create it.
3. In the window that appears, click **Download JSON**, and also copy the client ID and secret to your password manager.

**Google shows the secret only this once.** If you lose it, add a new secret under **Clients**.

## 7. Sign in

Copy the downloaded file to the BackupPC server and run this there, with your own host name instead of `gdrive-api`:

```sh
sudo -u backuppc /usr/share/backuppc/bin/BackupPC_gdriveAuth setup --write gdrive-api --client-file /path/to/client_secret.json
```

The BackupPC user must be able to read that file. If you leave out `--client-file`, you are asked for the ID and secret instead.

The host must already exist in BackupPC (web page "Edit Hosts"), and needs a config file of its own, not a symbolic link to another host's.

The program shows a long address. Open it in a browser, sign in with the account from step 1, and allow access. You do this twice, once for each login.

- **Browser on the server itself:** the program continues by itself.
- **Browser on another computer:** the last page fails to load. That is expected. Copy its full address, which starts with `http://127.0.0.1:`, and paste it
  into the program. The address contains a one-time code, so do not post it anywhere.

If Google shows an "unverified app" warning for your own External app, choose **Advanced** and continue.

You then see the settings, with the secrets hidden, and are asked before they are saved. **Delete the downloaded file afterwards.**

## 8. Test it

```sh
sudo -u backuppc /usr/share/backuppc/bin/BackupPC_gdriveAuth check gdrive-api
```

This tests both logins and every share, and changes nothing.

`setup --write` saves these settings in the host's config file, usually `/etc/backuppc/pc/<host>.pl`. You can also add them by hand:

```perl
$Conf{XferMethod}               = 'gdrive';
$Conf{ClientNameAlias}          = 'www.googleapis.com';
$Conf{GDriveClientId}           = '...apps.googleusercontent.com';
$Conf{GDriveClientSecret}       = '...';
$Conf{GDriveTokenSecret}        = '...';    # backup login
$Conf{GDriveRestoreTokenSecret} = '...';    # restore login, optional
```

If you do, make sure that other users cannot read the file: `chmod o-rwx /etc/backuppc/pc/<host>.pl`. Anyone who can read it can read your Drive.

To back up a computer listed under "Computers" in Drive, open it in a browser, copy the address of the page, and run:

```sh
sudo -u backuppc /usr/share/backuppc/bin/BackupPC_gdriveAuth add-share gdrive-api My-Laptop 'https://drive.google.com/drive/folders/1AbC...'
```

## 9. Removing access

- **Stop all access:** open <https://myaccount.google.com/permissions>, choose your app, and remove it. Both logins stop working at once.
- **The client secret leaked:** add a new secret under **Clients** in the console, remove the old one, and run step 7 again with the new one.
- **A login leaked:** remove access as above, then run step 7 again.

## 10. If something goes wrong

| Message | What to do |
|---|---|
| "the client ID or client secret is wrong" | Compare both with the console. A client is deleted after six months without use; if so, repeat step 6 |
| "the saved login ... has expired or was revoked" | Run step 7 again. If it happens every 7 days, see step 5 |
| "the Google Drive API is not enabled" | Step 2, then wait a few minutes |
| "does not have the access level this needs" | Run step 7 again, and tick every box that Google shows |
| Google shows `client_user_mismatch` | You signed in with a different account than the one that created the Personal app |
| "two different Google accounts" | Run step 7 again and choose the same account both times |
| "is a symbolic link" | Give the host a config file of its own |
| "could not look up Google's address" | Check the server's network connection and DNS |
| "the connection was not secure" | Check the server's clock, and install or update the `ca-certificates` package |
| "BackupPC has no host" | Add the host on the web page "Edit Hosts" first |

Accounts in Google's Advanced Protection Program may not allow apps like this one. Google Workspace administrators can also block them.
