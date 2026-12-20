# QNAP AutoRenew

Obtain and renew the HTTPS certificate on a QNAP NAS using lego v5 and HTTP-01. The ACME CA must be able to reach the NAS web server on port 80 and read its `/.well-known/acme-challenge/` path. An internal CA such as smallstep can do this over your LAN.

## Set up a new installation

1. Put `renew.sh`, `register.sh`, `common.sh`, and the [lego v5 Linux binary for your NAS architecture](https://go-acme.github.io/lego/install/) in a root-controlled directory on a persistent share, such as `/share/lego`. Keep this directory outside the webroot and inaccessible to other users through NAS share permissions. Run the scripts as root. They use Bash, OpenSSL, and tar with gzip support. If a tool is unavailable on the cron PATH, set the cron PATH or use its absolute path where configurable. Sending email requires a curl build that lists SMTP and SMTPS in `curl --version`.
2. Create `/share/lego/autorenew.conf` as root with mode `600`. This file is sourced by Bash and should only be writable by root. Use absolute paths.

   ```bash
   DOMAIN='nas.example.com'
   ACME_URL='https://ca.example.com/acme/acme/directory'
   ACME_EMAIL='admin@example.com'

   # Defaults use the directory containing the scripts.
   LEGO_BIN='/share/lego/lego'
   LEGO_STORE='/share/lego/.lego'
   WEBROOT='/share/Web'

   # Optional with a store on a persistent share. Required for a store in HOME.
   # The archive's parent directory must already exist on a persistent share.
   # BACKUP_FILE='/share/lego-backups/nas-lego.tar.gz'

   # For an internal CA whose ACME endpoint uses a private trust root.
   # export LEGO_CA_CERTIFICATES='/share/lego/ca-root.pem'

   # Use smtp:// with required STARTTLS or smtps:// for implicit TLS.
   SMTP_URL='smtp://smtp.example.com:587'
   MAIL_FROM='nas@example.com'
   MAIL_TO='admin@example.com'
   # SMTP_NETRC_FILE='/share/lego/smtp.netrc'
   ```

   If your relay requires authentication, set `SMTP_NETRC_FILE` to a root-owned file with mode `600` containing a netrc entry such as `machine smtp.example.com login nas@example.com password YOUR_SMTP_PASSWORD`. Keep it on a private persistent share. Omit all SMTP settings to use job output without email.

   The contact email defaults to `admin@<domain>`. Set `RENEW_DAYS=30` for a fixed 30-day renewal window. The config invocation defaults to lego's automatic timing, which also accommodates short-lived certificates. The scripts use `--accept-tos` to accept the configured CA's terms.

   If your appliance uses different deployment paths, set `STUNNEL_PEM`, `QTHTTPD_SCRIPT`, and `STUNNEL_SCRIPT` to the appropriate absolute paths. Their defaults are `/etc/stunnel/stunnel.pem`, `/etc/init.d/Qthttpd.sh`, and `/etc/init.d/stunnel.sh`. Set `CURL_BIN` if you need to specify curl's location. Keep both scripts in the same directory so they share the default lock directory, `.autorenew.lock.d`. If you set `LOCK_FILE`, both scripts use that absolute path plus `.d`, outside the lego store.

3. Register the account, then issue and install the first certificate.

   ```sh
   /share/lego/register.sh --config /share/lego/autorenew.conf
   /share/lego/renew.sh --config /share/lego/autorenew.conf
   ```

   Registration can add an account to an existing lego store. To reuse an account, use its existing `ACME_URL` and `ACME_EMAIL`, or set `LEGO_ACCOUNT_ID` if it was registered with a custom ID. Run `/share/lego/lego accounts list --path /share/lego/.lego` to inspect existing lego v5 accounts, substituting your configured binary and store paths.

4. Verify that the CA can reach the challenge path, the NAS HTTPS endpoint serves the new certificate, and the relay delivered the installation email if configured. Edit `/etc/config/crontab` and add a daily run. Keep job output available for diagnostics.

   ```cron
   15 4 * * * /share/lego/renew.sh --config /share/lego/autorenew.conf
   ```

   Reload cron with `crontab /etc/config/crontab && /etc/init.d/crond.sh restart`. Check the entry after a reboot. [QNAP cron instructions](https://www.qnap.com/en/how-to/faq/article/how-to-add-jobs-to-crontab-to-schedule-a-job)

## Upgrade an existing lego v4 installation

1. Pause the cron job. Locate the actual v4 lego storage root containing `accounts/` and `certificates/`. The old script checked the certificate directory passed on the command line but did not pass `--path` to lego. Check the working directory of the old cron job and root's home for `.lego`. Keep a secure copy of the entire store, including the ACME account key.
2. Copy the store to the chosen persistent location. Run the migration with the v5 binary and confirm its prompt. Use the store root as the path.

   ```sh
   umask 077
   /share/lego/lego migrate --path /share/lego/.lego
   ```

3. Configure the same CA directory URL and registration contact as before. Run both commands from the setup instructions and check the resulting certificate before re-enabling cron. [lego v5 migration guide](https://go-acme.github.io/lego/migration/cli/)

The legacy command `renew.sh /share/lego/lego /share/lego/.lego/certificates nas.example.com https://ca.example.com/acme/acme/directory` still works and defaults to a 30-day window. Its second argument points to `certificates/` inside the migrated store. Use the config invocation for scheduled SMTP and backup settings.

## Recovery and notifications

HTTP-01 token files must be readable by the web server, and the server must be able to traverse the directories that lead to them. Renewal lets lego publish its token files with mode `644` and repairs token files and directories owned by the renewal user that were created with the earlier restrictive permissions. If you use a symlink for either challenge directory, make sure the web server can traverse the symlink target. [lego HTTP-01 webroot setup](https://go-acme.github.io/lego/obtain/http01/)

When a registration or renewal is already running, another invocation reports that the lock is held. The scripts release the lock on exit and can recover it when the recorded owner process has ended. If the lock persists after an interruption, confirm that registration, renewal, and any child processes have stopped before removing the lock directory reported in the job output.

The store contains ACME account credentials and certificate private keys. Keep the archive private and outside the store itself. After successful registration or a successful lego run with valid certificate files, the scripts write a fresh archive and atomically replace the previous backup. On the first run after firmware wipes the active store, either script restores the archive before contacting the CA. A missing or empty store can be restored automatically. If the active store is partial, preserve it elsewhere and leave the configured location absent to restore a known-good archive. If the archive is damaged and the active store is intact, move the damaged archive aside to let the next run create a new one.

The renewal job installs the bundled PEM and restarts the configured QNAP services when needed, including when firmware has replaced the deployed PEM. A failed restart triggers rollback and leaves the certificate available to retry deployment on the next run. Email is sent after successful installation or on failure when SMTP is configured. Scheduled checks with no deployment send no success email. If email delivery itself fails, the script reports this in job output and returns an error after any completed deployment.

This script is provided as-is with no warranty or support.
