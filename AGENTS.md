# SSM — Operating Manual for Coding Agents

`CLAUDE.md` imports this file (`@AGENTS.md` — Claude Code's include syntax); edit
only AGENTS.md. This is not a project description — it is the operating manual.
Follow it literally. When this file and the code disagree, the code wins; fix this
file in the same commit and say so.

**Product**: Secure SSH Manager — a web app that manages `authorized_keys` files across
many hosts. Elixir/Phoenix LiveView UI + a wire-compatible `/api/v2` JSON API, SQLite
via `ecto_sqlite3`, htpasswd auth (session cookies for the UI, HS256 JWT for the API).

**History you must know**: SSM was a Rust/Actix/Diesel app, rewritten in
Python/FastAPI + React, then rewritten again in Elixir/Phoenix. The Python and React
stacks (`backend/`, `frontend/`) and the old nginx+uvicorn image (`docker/app/`) were
**deleted** — everything lives in `phoenix/` now. Ghosts of both previous stacks
remain in old docs, the CHANGELOG, and `.secrets-whitelist`. There is no `Cargo.toml`,
no FastAPI, no npm, no Alembic. If you find a reference to any of those, it is stale —
do not act on it (see mistake #9). The database schema, however, still carries its
Diesel/Alembic ancestry — inherited production DBs are adopted in place, never
recreated.

---

## 1. Orientation

| Path | What lives there |
|------|------------------|
| `phoenix/lib/ssm/` | Domain contexts: `hosts.ex`, `users.ex` (+ `user_key`, `key_parser`, `bulk_ops`), `authorizations.ex`, `grants.ex` (+ `expansion`, `drift_check`), `diffs.ex` (+ `status_cache`, and the persisted periodic check: `host_checks`, `sync_check`, `sync_scheduler`), `activity.ex`, `auth/` (htpasswd, JWT token), `release.ex` (prod migrate) |
| `phoenix/lib/ssm/ssh/` | `client.ex` (behaviour), `erlang_client.ex` (prod), `mock_client.ex` (tests), `safety.ex` (readonly markers), `script_runner.ex`, `cache.ex` |
| `phoenix/lib/ssm_web/live/` | LiveViews for dashboard, hosts and sync (shared `DiffLive`), users, keys, authorizations, grants, activities, login |
| `phoenix/lib/ssm_web/api/` | `/api/v2` plumbing: `auth_plug.ex` (bearer JWT), `envelope.ex`, `errors.ex` (stable error codes), `params.ex` |
| `phoenix/lib/ssm_web/controllers/api/` | One controller per API domain: auth, hosts, users, keys, authorizations, diffs, activity_log, info |
| `phoenix/priv/repo/migrations/` | Ecto migrations. `20260101000000_baseline_schema.exs` **adopts** Diesel-/Alembic-era DBs in place (fills gaps, stamps) — read it before touching the schema. |
| `phoenix/test/` | ExUnit: context tests under `ssm/`, LiveView + API contract tests under `ssm_web/`, fixtures in `support/` |
| `phoenix/compose.yml` | Dev environment — docker-only toolchain, no local Elixir. Mounts `phoenix/keys/` read-only. |
| `phoenix/Dockerfile` | Production `mix release` image (build context = repo root; serves :80, migrates on start) |
| `docker/` | Production deployment: `compose.yml` + `data/` volumes (db/config/keys/logs — same layout and data as the previous python image) |
| `justfile` | The command interface. Prefer `just <target>` over raw commands. |

**Data model** (SQLite, table names are singular — Diesel parity): `host`, `user`,
`user_key`, `authorization`, `activity_log`. `authorization` links user↔host with a
remote `login` — a new or changed login (authorization or grant) must match
`Ssm.Authorizations.Login`: a POSIX name (`[A-Za-z_][A-Za-z0-9_.-]{0,31}\$?`) or an SSSD/AD
`user@domain` (local part as before without `$`, up to 64 characters, then `@` and dot-separated
labels `[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?`, 128 characters in all; `DOMAIN\user` refused);
stored legacy logins stay editable and are copied by split/merge. Anything sent to a host must pass
the weaker `Login.host_safe?/1` (not empty, not all digits, no leading `+`/`-` — getent reads `+0` as
uid 0 — no whitespace, `:`, `/` or control character): a sync skips a stored login that fails it
("invalid login"), the listing drops such entries, and `script.sh` (`login_ok`) refuses it as
`unsafe (invalid_login)`. Key type and material are immutable after creation
(`UserKey.edit_changeset/2`); imported/host-read comments are cut to the 128-character name limit.
`host.disabled` blocks all SSH operations. `operators` (OIDC web accounts) and newer tables for the mctl
contract are plural (contract spec names): `customers`, `groups`, `host_groups`, plus
the `mctl_contract` library's `mctl_tokens`, `mctl_jobs`, `mctl_idempotency`, and `host_checks`
(last result of the periodic key check per host, `ON DELETE CASCADE`), `host_postures` (last login
posture read per host, see "Login security", `ON DELETE CASCADE`), `posture_acks` (acknowledged
findings, same section), and `managed_logins`
(every `(host, login)` that ever held a grant; written by `Authorizations.create_authorization/1`,
`ON DELETE CASCADE` — a sync empties such a login's file after its last grant is gone; pruned only by
`Ssm.Hosts.ManagedLogins.forget/4`: admin "Managed logins" in the host page's "Host settings"
menu, or `DELETE
/api/v2/hosts/{id}/managed-logins/{login}`, only without authorizations and when `script.sh
has_keyfile` says the host has no file for it — an unknown login or missing home answers `unknown`,
exit 1, never "no"; asked again under the host lock right before the delete — audited
`forget_login`; residual race: a file someone creates on the host after that last answer is not
seen). Exception, admin choice in the diff page ("Remove login from host", shown only for a login
whose listing `home_state` is `unknown_login`): it deletes the login's manual authorizations on the
host (a grant row refuses) and calls `forget/5` with `unknown_login: :forget`, which accepts a fresh
listing's `unknown_login` as "no file" (a missing or unreadable home still refuses); the audit entry
carries `login_unknown_on_host: true`. Risk, stated in the confirm: a directory outage looks the
same, and a file that comes back with the login is no longer emptied by a sync.
**Grants** (ADR-0012 phase 2, `Ssm.Grants`, `Ssm.Grants.Expansion`, page `/grants`): table `grants`
(`ssh_user_id`, `customer_id` XOR `group_id`, the creator's scope as id lists `scope_customer_ids` /
`scope_group_ids` — nil = all, `login`, `comment`, `created_by`; all FKs `ON DELETE CASCADE`) is
expanded into `authorization` rows with `grant_id` (FK cascade; nil = manual row). Every trigger
(grant create/delete, `Hosts.update_membership/3` incl. host create, host delete, contract customer
merge/delete/rename and group delete/rename, manual row update/delete) runs
`Expansion.reconcile/2` — a full, idempotent per-host reconcile — in its own IMMEDIATE transaction
(`Ssm.Grants.transaction/1`). A manual row wins; grant rows are read-only (`{:error, :grant_row}`,
API 409 `CONFLICT`). Deleting or moving a manual row whose place a grant row would take with fewer
restrictions (`Options.weaker?/2`) is refused (`{:error, {:grant_takeover, grant_id}}`, API 409 `CONFLICT`). Rows a reconcile removes mark the host in `pending_revocations`
(`Ssm.Diffs.Revocations`, Hosts page badge and "Pending sync" filter, header count on every page via
`SsmWeb.PendingSync`; every other access-reducing write too — see "State machines") until a fully successful sync clears exactly the mark it read at its start. `SSM_REVOCATION_SYNC=on` (default off) adds the
removal-only sync (`Ssm.Diffs.RevocationSync`, `Diffs.removal_sync_reported/2`): marks made in a
transaction are collected per process and started by the outermost `Ssm.Grants.transaction/1` after
commit (dropped on rollback), async under `Ssm.Diffs.TaskSupervisor`, under `Ssm.Hosts.WriteLock`;
it keeps the host's own lines whose key is still authorized (a line whose options are
`Options.weaker?/2` than the DB's non-empty options becomes the DB line), never adds, skips logins without a file
and unread (linked) files, honours disabled/readonly/unsafe/own-key; audited as `ssm (revocation
sync)`, action `sync_revocation|sync_revocation_partial|sync_revocation_failed` (a manual sync stays
`sync|sync_partial|sync_failed`), `mode: removal_only`; a run that raises or exits (SSH timeout) is
audited `sync_revocation_failed` too. Retries: every `SyncScheduler` tick (so only while
`SSM_SYNC_INTERVAL` is on) calls `RevocationSync.retry_pending/3` — a still-pending host is synced
again 1, 2, 4, … (max 16) intervals after its mark (`plan_retries/4`, state in the scheduler; a new
mark restarts it). Tests: `config :ssm, :revocation_sync_runner, :inline`. Every outer
transaction that touches authorizations uses `Ssm.Grants.transaction/1` (IMMEDIATE); a scoped write
makes its scope/role checks inside it (`Ssm.Grants.checked/1`, `Users.if_writable/4`: `{:refused, _}`
commits only the audit entry). SQLite `busy_timeout` is 15 s (`config/config.exs`). Audit:
`grant_create|grant_delete`, `grant_add|grant_remove|grant_move` (trigger, `grant_id`, `job_id`,
`request_id`); the actor is the ctx actor, else the process actor (`Ssm.Grants.put_actor/1`, set by
`UserAuth` on LiveView mount and by the `/api/v2` auth plug), else `ssm`.
`Ssm.Grants.DriftCheck` logs drift every 15 min (`config :ssm, :grants_drift_check`, off in tests).
Who may create: admin any; operator only targets in its scope (`{:error, :out_of_scope}`); others
`{:error, :forbidden}`. Migration `20261109100000` has no `down` (SQLite cannot drop an FK column).
Firewalls (`script.sh`, section "Firewalls"): OPNsense and pfSense write every `authorized_keys`
from their configuration, so on a box with `php` a write (`set_authorized_keyfile`, after all its
checks) stores the lines as the keys of the configuration's user with the login's name and uid (one
exception: login root on pfSense is the uid-0 user, admin; a uid two users share is never mapped)
through the box's own PHP code, run in `/` (pfSense's include path starts with `.`: never in a
login's `~/.ssh`; before 2.7, without `config_get_path`/`config_set_path`, it uses the global
`$config`); OPNsense then runs `configctl auth sync user`. Only key lines are accepted (`unsafe (firewall_lines)`); the keys read
back from the configuration (kept and put back on failure) may also hold `#` comment lines; a linked or otherwise
unsafe `authorized_keys` is refused (the box would write through it; a link put there in the instant
of the box's write is still followed); the file must end up with exactly the
new keys, else the keys from before are put back and the write fails. No ssm header is written: a
marker `~/.ssh/.ssm_managed` makes the login "managed", the keys from before the first write stay in
`authorized_keys.backup.<random>`. A login without a user in the configuration is readonly for that
login only (`not a user in the firewall's configuration`, scope user); a firewall without `php`
(OPNsense: or without `configctl`) is host-wide readonly (`Product is pfSense`, `Product is OPNsense`). pfSense: root and admin are one
account (uid 0, `/root`); the listing names the file in `$HOME` after the login ssm connected with
(`LOGNAME`, `pfsense_ssh_login`), so the host's SSH user may be `admin` or `root` and the access goes
to that login; the other name is refused as `unsafe (shared_home)`. Reads stay on the file. Tested against a simulated box
(`test/ssm/ssh/script_firewall_test.exs`); on the real boxes only the read side was run.
TrueNAS (SCALE: kernel `+truenas`, CORE: `TRUENAS`) is the same kind (`firewall_kind` `truenas`):
with `midclt` and `python3` a write is `midclt call user.update <id> {"sshpubkey": …}` (JSON from
`python3 -I`, run in `/`; user found by `user.query` name, mapped by name and uid as above) and the
middleware writes the file; without them it stays host-wide readonly (`Product is Truenas
Scale|Core`). Simulated in `test/ssm/ssh/script_truenas_test.exs`; on a real box only reads were run.
Proxmox VE (`script.sh` `pve_keyfile`): root's `~/.ssh/authorized_keys` is a link to the cluster file
`/etc/pve/priv/authorized_keys` (pmxcfs, shared by every node). For a uid-0 login with a safe
`~/.ssh` whose `authorized_keys` link text is exactly that path, and a plain root-owned single-link
cluster file, the listing reads the cluster file and a write goes there (`pve_set_keys`: stale check
on the cluster file, a copy of a handwritten file as `authorized_keys.backup.<random>` next to it,
header + content into a fresh `O_EXCL` temp file in `/etc/pve/priv`, renamed over the file); the
link stays. Every other link (another login, another target) is handled as before. A write that
drops a node's own key (comment `root@<node>` for a node under `/etc/pve/nodes`) is refused
`unsafe (pve_node_key)`. A write changes root's keys on every cluster node, so the nodes are ssm
hosts sharing one file: different access for root per node makes them overwrite each other.
Simulated in `test/ssm/ssh/script_proxmox_test.exs`; not run on a real host yet.
Sync and readonly markers (`Ssm.Diffs.sync_host/2`): a host-wide marker (`system_readonly`, vendor
platform) stops a sync before any write; a login's own `~/.ssh/user_readonly` counts only when root
owns it (`script.sh` `user_readonly_state`, `find -user 0`), inside a `~/.ssh` that root owns and
group/other cannot write, and its first line is not ssm's keyfile header — else it is
`tampered` (reported in `readonly_ignored` as "user_readonly unsafe (tampered?) …", never honoured:
in a user-owned `~/.ssh` the user could rename ssm's own root-owned `authorized_keys` to
`user_readonly`) — and then skips only that login, the
others are written and the sync fails with `{:ssh_readonly, _}` naming skipped and written logins (a
partial sync, API 409 `SSH_READONLY`). A `user_readonly` owned by anyone else is ignored (reported as
`readonly_ignored`, shown in the diff and the audit entry); the marker must be a plain file with one
link, and its content is never shown (fixed reason `user_readonly (root-owned)`). `script.sh` runs as
root and never reads or writes through a link (one exception: root's Proxmox VE link, above). A symlinked/hardlinked/non-regular `authorized_keys`
is reported `unsafe` (`symlink|hardlink|special`), not read, but still written: the entry is
replaced, never written through, so revocation reaches it. A login without `~/.ssh` gets one at write time
(`script.sh` `ensure_ssh_dir`: only in a home that exists and is no symlink, `mkdir` under
umask 077, then a `pwd -P` re-check inside the new directory and `chown` of the cwd to the
getent uid:gid — never a path — only while the cwd is still empty, root-owned, owner rwx and no
group/other bits; refused when the home's parent is writable by the login (owner, primary group
or world; uid 0 exempt)); an unknown login, a relative, missing or symlinked home is refused `unsafe (home)`, a sync
skips that login ("no usable home"). `set_authorized_keyfile <login> <ssh_user>` (`ScriptRunner` passes
`target.username`; a blank one is refused before SSH, an SSH user getent does not know is
`unsafe (ssh_user)`, as is the SSH user's own write when its home is not `$HOME`) refuses a login
other than the SSH user whose resolved home (`pwd -P`) is the SSH user's or `$HOME`
(`unsafe (shared_home)`, uid-0 aliases like `toor`): that file holds ssm's own
key, which ssm places by login name (`host.username`) — a sync skips such a login ("not
managed: shares the SSH user's home"). A symlinked `~/.ssh` (or one resolving
outside the home) is `unsafe: ssh_dir`: not read, not written, skipped by a sync as "revocation
blocked: unsafe ~/.ssh" (diff, periodic check, audit). Writes: cwd-pinned in the real `~/.ssh`, a
fresh `O_EXCL` temp file (umask 022: root-owned 0644, as before), a handwritten file renamed to
`authorized_keys.backup.<random>`, final rename with `mv -T`/`mv -h`, then the entry must be a
plain file with the renamed file's inode (else `unsafe: race`); a host whose `mv` has neither
option (old busybox) is refused (`unsafe: no_safe_rename`), a real directory there too (`unsafe:
link-to-dir`), both per-login skips. An unsafe `~/.ssh` also sets the login's `read_error` (API diff);
`SyncCheck` keeps it as blocked drift, not a host error. Reads: time-bounded; with perl (`Fcntl`)
opened `O_NOFOLLOW|O_NONBLOCK` and the opened file checked (regular, one link, same dev+inode as the
entry); without perl on Linux the opened fd is checked via `/proc` (same inode as the entry, one
link); elsewhere the entry is checked before and after the read. The listing uses no temp file.
Every sync outcome is audit-logged (`Ssm.Diffs.SyncAudit`). Sync (full and removal-only,
`RevocationSync.run/2` incl. its audit), `KeyRemoval` and
`ManagedLogins.forget` run under one per-host lock (`Ssm.Hosts.WriteLock`, `:global`, re-entrant
for the holder through the process dictionary — a bare nested `:global.trans` releases early);
the listing reports each file's `sha256` and a write passes it back (`set_authorized_keyfile
<login> <ssh_user> <sha256>`): a file changed since the read is refused `(stale)`, a sync skips
the login. The diff page's "Add access" per login (`SsmWeb.AddAccessDialog`, events
`add-access-open|validate|save|cancel`, not for viewers or disabled hosts) creates one access row
for that host and login through `Authorizations.create_authorization/3` (host and login fixed in the
dialog, not taken from the form; certificate authorities only for admins). `Ssm.Diffs.KeyRemoval` has no UI caller: in the web UI only the "Sync" buttons write to
a host (user decision 2026-11-09). KeyRemoval reads the login fresh,
re-diffs it (`Diffs.login_diff_for_write/2`, refuses without the own key like a sync), drops
only lines still `extra_on_host` and writes the rest through `set_authorized_keyfile`;
readonly/unsafe logins refused, audited (`remove_keys`/`remove_keys_failed`, fingerprints only).

**State machines**. *Revocation pending* (ADR-0012 §6) is owned by `Ssm.Diffs.Revocations`
(the state, table `pending_revocations`, one row per host), `Ssm.Diffs.RevocationSync` (the opt-in
removal-only sync) and `Ssm.Hosts.WriteLock` (one host write at a time); nothing else writes the
table. States: none → pending(reason, t) → none. `Revocations.mark/2` (or `mark_user_hosts/2`)
enters or re-enters pending — a new mark replaces reason and t. A fully successful sync (full
or removal-only) leaves it, and so does a clean read (`Diffs.host_diff/2`: every login read, none
home-less/unsafe/blocked, no `extra_on_host` line; clears exactly the mark seen before the read): under the write lock it reads the mark (`seen/1`) before any grant, and
afterwards `clear/2` deletes exactly that (host, t), so a mark committed while it ran stays. A
partial/failed sync, `KeyRemoval`, offboarding scrub and `forget` never clear. Marks are made in the
domain function, inside the write's `Ssm.Grants.transaction/1`, and hand off to `RevocationSync`
only after commit. Marking writes: manual row delete and move (host, login or SSH user changed —
the old host), every reconcile that removes grant rows (grant delete, host leaves customer/group,
customer merge/delete, group delete, user delete/merge, offboarding), SSH user disabled or deleted
(also bulk delete and merge sources: every host of the user), split (the user's grant hosts — grant
rows are not copied), key deleted or moved (the old owner's hosts), `People.remove_authorizations/3`
and `People.delete_keys/1`, and a row whose new options grant less (`Options.weaker?(old, new)`: a
restriction entry added or changed, a permissive option removed). An options change that only widens
is not marked. `test/ssm/diffs/revocation_marks_test.exs` has one row per
access-reducing operation — a new one adds its row.
*Manual sync* (diff page "Sync", per-row sync, "Sync all", `/api/v2` sync) is owned by `Ssm.Diffs.SyncRunner`
(a GenServer; pure transitions in `Ssm.Diffs.SyncRunner.State`, table-tested). Per host: idle →
running(run) → idle. `SyncRunner.run/3` claims only idle hosts (a running one comes back as
`busy`: the page shows "A sync of <host> is already running."), runs sync and `SyncAudit` entry
under the host's `WriteLock` in a task under `Ssm.Diffs.TaskSupervisor` (not linked to the
LiveView — closing the page mid-sync still finishes and audits), frees each host when its audit
is written and the rest when the run ends or crashes; the caller only waits for the reply. Option `:progress` (a pid) gets
`{SyncRunner, :progress, {:claimed, n} | {:started, host} | {:done, host, ok?}}`; the Hosts page's "Sync all"
shows it as a bar (`SsmWeb.SyncProgress`, state only in the starting page).
`DiffLive` keeps `syncing` as a page flag and refuses a second start server-side. The `/api/v2`
sync (`POST /diffs/{host_id}/sync`, `DiffController`) goes through `SyncRunner.run/3` too, actor =
token subject; a busy host is 409 `SYNC_RUNNING` with `Retry-After` at once (no audit row).
*Audit actions* are owned by `Ssm.Activity.Actions` (catalog atom → stored string; stored
strings never change — `test/ssm/activity/actions_test.exs` snapshots them and fails on an
uncataloged `action: "…"` literal in `lib/`) and `Ssm.Activity.Entries` (the host/user/key/
authorization write entries, shared by the hosts/users/keys/authorizations pages and `/api/v2`).
Every successful `/api/v2` host, user, key and authorization create/update/delete logs exactly one
entry there, actor = token subject, details `via: "api"` (logged in the controllers; the context
functions take no actor).

**Web login** (ADR-0011, `lib/ssm/oidc/`, `ssm_web/oidc_controller.ex`): `.htpasswd`
users are local admins (session `ssm_user`). With `OIDC_ISSUER` set, SSO users are
`Ssm.Accounts.Operator` rows (table `operators`, roles admin/operator/viewer; named so
because `Ssm.Users.User` is the SSH target user), session `operator_id`, checked
against the row on every request/mount (disabled, `session_revoked_at`, absolute
expiry). `viewer` is read-only through one allow-list, `SsmWeb.ReadOnly` — a new
LiveView write event is blocked for viewers by default; add only read-only events to
its `@read_events`. Tests use the fake provider in `test/support/fake_oidc_provider.ex`
via `SsmWeb.OIDCCase`. Logout (`UserAuth.log_out_user/1`): after the local session ends, an
OIDC operator is redirected to the provider's `end_session_endpoint` (RP-initiated logout,
`Ssm.OIDC.Logout`; query `client_id`, `post_logout_redirect_uri` = ssm's sign-in URL,
`id_token_hint`) unless `OIDC_RP_LOGOUT` is `false`/`0`/`off`/`no` (default on), the provider
has no such endpoint or its discovery cannot be read — then the normal sign-in redirect.
A random `state` is always added. `id_token_hint` comes from the raw ID token of the login: at
most 1500 bytes it sits in the session encrypted (`Plug.Crypto`, salt `ssm oidc id_token_hint v1`),
larger ones in `Ssm.OIDC.TokenStore` (ETS, TTL = `OIDC_SESSION_MAX_HOURS`, deleted at logout) with
only a random reference in the session; never logged. `.htpasswd` users are unaffected. `/api/v2` bearer tokens are independent of all this.

**Operator scope** (ADR-0012 phase 1, `Ssm.OIDC.Roles`, `Ssm.Accounts.scope/1`): every OIDC
login carries `orbit_customers` and `orbit_groups` (host-group slugs); each must be exactly
`["*"]` or a non-empty slug list (a mixed `["*", "x"]` is malformed). `operator`/`viewer` with
a missing or malformed claim are refused; only `OIDC_GROUPS_DEFAULT=*` lets a missing groups
claim count as `*`. `admin` is global: missing claims count as `*`, a non-`*` scope is refused
(no downgrade). Refusals are audited as `oidc.login_refused` with `reason`
(`customers_missing|customers_malformed|groups_missing|groups_malformed|admin_scoped`, plus the
older ones). Unknown slugs are dropped and logged. Both lists are stored on the operator
(`customers`, `groups`, JSON) and overwritten at every login; a role or scope change
disconnects open LiveViews, and the periodic re-check ends a view whose scope changed. The
session's `current_user` carries `scope` (`Ssm.Scope`; local `.htpasswd` users: global).
`Ssm.Scope` is the only place that turns a scope into queries (`filter/3`, `hosts/1`,
`fetch_host/2`, `in_scope?/2`): a host is in scope when (customers `*` or its customer listed)
and (groups `*` or ≥1 of its groups listed); hosts without customer/group only for `*`. Context
functions that take a `%Ssm.Scope{}` first (`Hosts.list_hosts/1`, `get_host/2`,
`Authorizations.list_authorizations/2`, `create_/update_/delete_authorization`, `bulk_grant/5`,
`Activity.list/2`, `HostChecks.stored/1`, counts) serve the web UI; the scope-less ones stay
global for `/api/v2`, the mctl contract and background jobs. Every LiveView passes
`Scope.of(current_user)` and re-reads the host through the scope in every event (never from
mount-time assigns); an out-of-scope id acts as a missing one ("not found"). Scoped users
cannot create hosts or pin all host keys, and `Hosts.update_host/3` drops their changes to the
connection fields (`address`, `port`, `username`, `key_fingerprint`, `jump_via`) and refuses a
host other hosts jump through (`:jump_host`); only admins set `jump_via` (jump hosts are global).
`Hosts.delete_host/2` refuses a jump host in use for every UI user (`jump_via` cascades), as mctl
does. Bulk grant intersects client-sent host ids with the scope. Permissive authorized_keys options
(`Options.admin_only/1`: `environment`, `cert-authority`, `user-rc`, `permitopen`, `permitlisten`,
`pty`, `port-forwarding`, `agent-forwarding`, `X11-forwarding`, `tunnel`, `no-touch-required`) are
admin-only on the scoped write paths: `create_/update_authorization` and `bulk_grant` take
`role:` in `opts` (`Options.validate_role/2`, fails closed without a role; a comment-only edit of
an admin's grant passes, moving it does not; removing or changing a restriction entry the stored row
carries — `Options.missing_restrictions/2`, name and exact value — is admin-only too); the scope-less
`/api/v2` path is unchanged.
Activity entries of a host carry `activity_log.host_id` (cleared by `Hosts.delete_host/1`, SQLite
reuses ids); a scoped user sees those of hosts in scope plus its own hostless ones. SSH user catalog: every web user
reads all SSH users and keys; a scoped user changes a user, its keys, split/merge/bulk delete and
diff-page key assignment only for SSH users that are `Users.writable?/2` (≥1 authorization, all
in scope; a user without authorizations is read-only until authorized in scope) — scoped writes in `Users`, `BulkOps` and `KeyAssignment` (`:scope`) return
`{:error, :out_of_scope}` otherwise; creating SSH users stays allowed. For a non-admin, the same scoped writes (`Users.create_key/3`,
`update_key/4` on a move or new key material, `BulkOps.split_user/5`, `merge_users/4`, `KeyAssignment.assign/1`
with `:role`/`:actor`) also refuse an SSH user holding a grant with admin-only options
(`Users.check_admin_only/3`, `{:error, :admin_only_options}`, fails closed without a role, audited
`admin_only_refused`). `test/ssm_web/scope_live_test.exs`
enumerates every LiveView route: a new page fails the suite until it is classified there.

**Login security** (`Ssm.Posture`, read only): `script.sh get_login_posture <login>…` reports, for
every account with a login shell (`getent passwd` plus the asked logins: expected + managed), its
password class from `/etc/shadow` or `/etc/master.passwd` (`usable|empty|locked|none`, `directory`
when not in the readable file, `unknown`; the hash never leaves awk), `id -Gn` groups, the
`sshd -T -C user=…,host=ssm-posture-check,addr=…` settings for an outside address (`203.0.113.1`)
and per `Match Address` range of `sshd_config(.d)`, and `sudo -n -l -U` output (8 KiB cap); host-wide
the daemon (openssh, dropbear with its arguments), su's PAM lines (`pam_wheel|pam_group|
pam_succeed_if|pam_rootok`), doas rules and the relevant groups. `ScriptRunner.get_login_posture/3`
decodes it; table `host_postures` keeps the raw report (`read_at`; a failed read keeps it and sets
`error`/`error_at`, a fixed `ErrorCode` sentence). Rated on display by pure modules:
`Ssm.Posture.Sshd` (password login: any address / some ranges / no), `Su` (su to root with root's
password, PAM group gates, `trust` = without password), `Sudo` (sudo and doas: all/limited/none,
NOPASSWD, root-shell commands) and `Rating` (levels `critical|warning|info|unknown|ok|na`, flags
`password_login|sudo_all|su_root`). `Posture.check_host/2` refuses a disabled host before SSH (and
forgets its row, as `Hosts.update_host/2` does on a disable); the `HostChecks.sweep/1` default
check runs it after each key check that reached the host. UI: the host page's tab "Login security"
(`?tab=security`, `Links.host_security_path/1`; the default tab "SSH keys" is the live diff, read over
SSH only while that tab is open), `SsmWeb.LoginPosture` (event `posture-check`, not for viewers), hosts list column and filters
`password_login|sudo_all|su_root`, dashboard tile. "Check login security" for many hosts
(`SsmWeb.PostureCheckAll`, event `posture_check_all`, not for viewers; `SSM_SYNC_CONCURRENCY` at a
time) under Hosts → Tools for enabled hosts in the filtered list or all enabled hosts in scope. Not in `/api/v2`, the checkmk export or the
access matrix. Acknowledgements (`Ssm.Posture.Ack`, table `posture_acks`, unique host+login+check
`ssh|su|sudo`, `ON DELETE CASCADE`): `Posture.ack/6` (scoped, comment required, stores the cell's
text as `finding`), `ack_all/4` (every open finding of a host with one comment, one transaction,
each audited as by `ack/6`) and `unack/5`, audited `posture_ack|posture_unack`; events
`posture-ack-open|save|cancel`, `posture-ack-all-open`, `posture-unack` (not for viewers). `Rating.rate/2` marks a cell `ack`
only while its text equals `finding` (else `stale_ack`); acknowledged cells count for neither
`worst` nor `flags`. `Posture.rated_all/1` rates all hosts of a scope with their acknowledgements
(hosts list, dashboard). Simulated in `test/ssm/ssh/script_login_posture_test.exs`; not run on a real host yet.

**Certificate authorities** (`Ssm.Certs`, `Ssm.Certs.Access`, `Ssm.Certs.Principals`, page
`/cert-authorities` `SsmWeb.CertAuthoritiesLive`, admin only): an SSH user with `user.kind = "ca"`
(default `person`, never cast from input) holding exactly one immutable key
(`Certs.create_ca/1`). Its access rows carry `authorization.principals` (JSON list, sorted, 1–32
names `[a-z0-9][a-z0-9._-]{0,63}` from the catalog table `cert_principals`), and
`Ssm.Diffs.KeyLine` renders them as `cert-authority,principals="a,b"[,<options>] <key> <name>`; a
CA row without valid principals is refused (`:ca_principals`, never written in any form, so the CA
key never lands as a plain key line). Every row write runs `Certs.Access.validate/1` (CA: ≥1
principal, from the catalog when new or changed; person: none); on the scoped paths only an admin
writes principals (`Certs.Access.validate_role/2`, `bulk_grant/6` `opts[:principals]`). A new or
changed `options` value refuses `cert-authority` and `principals`
(`Options.validate_changeset/1`); stored rows keep rendering. A CA takes no key add/move/delete
(`Users.create_key/1`, `update_key/2`, `delete_key/1`), no split or merge (`{:error,
:cert_authority}`), no grant (`Ssm.Grants`: grant rows carry no principals) and is skipped by
`Ssm.People`. Removed principals mark the host revocation pending. `/api/v2` neither reads nor
writes `kind` and `principals`. One line per CA and login: lines are identified by key
(`KeyParser.identity/1`), so several lines of one CA key are not supported.

**Vocabulary** (ADR-0014): *Access* = an SSH user may log in as a login on a host (an `authorization`
row, page `/access`, `SsmWeb.AuthorizationsLive`); *Grant* = the rule that creates such rows for all hosts of
a customer or host group (page `/grants`). The UI never says "authorization"; `/authorizations` and its
export redirect (301, query kept) to `/access` (`SsmWeb.LegacyRedirectController`). The JSON API,
module names and tables keep the old name (external contract).

**Access matrix** (`SsmWeb.AccessMatrix` pure data and URL state, `SsmWeb.AccessMatrixComponents` markup):
rows are SSH users, columns hosts, one login or `all` (view only counts). State in the URL: `q` (users),
`f[host]` (name/address/customer), `sort=user|row_total|host|col_total:asc|desc`, `hide=rows,cols`,
`kind=keys|ca` (only SSH users with keys / only certificate authorities); defaults are not written.
A click on a CA's cell (login view) opens `AccessMatrixComponents.cert_modal/1` (principals via
`SsmWeb.PrincipalPicker`, shared with the Access form and bulk dialog): add, change principals
(`update_authorization/4`, admin only through `Certs.Access.validate_role/2`) or revoke; the row is
re-read in the event. Events `matrix-cert-save|matrix-cert-revoke` (write, blocked for viewers). `?view=principals` (`SsmWeb.PrincipalMatrixComponents`)
is principals x hosts on the same `AccessMatrix.build/6` (rows `%{id: name, username: name}`, one entry per
principal of a CA row), drawn transposed: hosts are the table rows (`matrix-more` axis `rows`), principals the columns
(axis `cols`). It sends the same `matrix-params|hide|more` events
(`hide=rows` still hides principals); `patch_matrix` keeps the view. Editing there (admin, one login,
CA from `?ca=`, default first by name): `pmatrix-toggle` adds/removes one principal on that CA's row via
`create_/update_authorization` (re-read in the event); the last principal removed deletes the row
(`revoke_cell`). Its login list is every access entry's login, counted by principal entries. Totals (hosts per user, users per host) are computed once in `build/6` over
the filtered axes; hiding empty rows/columns follows from them. DOM bound (`AccessMatrix.window/4`,
`more/3`): columns (hosts; principals when transposed) are always drawn whole up to 400; rows while
rows x columns stay within 6,000 cells (`cell_budget/0`, `config :ssm, :matrix_cell_budget`;
measured on a prod build: ~0.135 ms load per cell), else a page of rows that fills the budget, and
"Show more" adds the next. A cell is small on purpose: short `.mx*` classes (app.css), static icons,
no `title` - hook `MatrixTitles` (app.js) builds the hover text from the row's and column's
`data-name`. One form (`matrix-form`/`pmatrix-form`) holds the
controls and the table: the searches sit in the table's top-left cell (`corner_search/1`: column
search at the top, row search at the bottom; inputs `<id>-search-cols|rows`) and stay when nothing
matches (the table is always drawn); one line above it: login ("Access as login", no counts), the
`hide` toggles (`hide_toggle/1`, buttons with `role="switch"`), `kind` as segmented radios, both
sorts, "Clear filters". The template must not read the big `cells` map through an
assign (change tracking compares it per access: 450 ms at 2,000 x 500) - `grid/4` hands it plain
visible data. Viewers may send `matrix-params|hide|more` (`SsmWeb.ReadOnly`); `matrix-toggle` is display only.

**Time zones** (ADR-0014): storage, `/api/v2`, CSV and outgoing payloads are UTC; the web UI shows and
accepts the viewer's zone. `app.js` sends the browser zone as LiveSocket connect param `tz` and cookie `tz`;
`SsmWeb.TimeZonePlug` copies the cookie into the session, `SsmWeb.TimeZoneHook` (on_mount of both
live_sessions) assigns `:time_zone` (connect param, else session, else `Europe/Berlin`, invalid values
silently dropped). `SsmWeb.TimeZone` (database `Tz.TimeZoneDatabase`, config `:elixir, :time_zone_database`)
formats `DD.MM.YYYY HH:MM` and turns local input into UTC (`local_to_utc/2`: a time in the spring-forward
gap moves forward by the gap, an ambiguous one is the first occurrence; `day_range/2` for day filters).
`<.local_time at zone={@time_zone}>` formats on the server; a new date/time input is read with
`local_to_utc/2` and shows `@time_zone` in its label. Deliberate UTC in the UI: none.

**Navigation**: `SsmWeb.Links` (imported in every LiveView) holds the cross-link paths
(`host_path/1` → diff, `user_path/1` → `/users/:id` `SsmWeb.UserLive` — the person page: paste/remove
keys and enable/disable there, only for a `Users.writable?/2` user, never a CA; "New SSH user" opens it —
`keys_path/1`, `grants_path/1`),
`host_link`/`user_link`/`copy_text` components, `short_key_line/1`, and `list_search` + `query_params/2`
+ `matches?/2` for list searches. List filters live in the URL (`push_patch`); `assets/js/app.js`
remembers each page's query in `sessionStorage` and restores it when the page opens without one.
Every `data-confirm` opens the styled `<dialog id="confirm-dialog">` of the root layout (`assets/js/app.js`
intercepts the click in the capture phase, before `phoenix_html`'s `window.confirm`);
`data-confirm-type="<text>"` makes the user type that text first (Hosts page "Sync all"),
`data-confirm-label` names the button. `<.modal>` is a `role="dialog"` with a focus wrap and does
not close on a backdrop click. A select of SSH users, hosts or grant targets is
`<.input type="select" searchable id=…>`: options sorted by label (also inside option groups;
`sort={false}` keeps the given order) and a search field filtered by the `SelectSearch` hook
(`assets/js/app.js`; it toggles `hidden`/`disabled` on options only, so LiveView patches stay
in charge).

**Host keys** (ADR-0008, `lib/ssm/ssh/host_key*.ex`, `lib/ssm/hosts/host_keys.ex`):
every connect verifies `host.key_fingerprint`; unpinned hosts are refused.
`Ssm.Hosts.HostKeys` (`pin/2`, `accept/3`, `pin_all/1`) is the only place that stores
keys (`offered/2` only reads); `probe_host_key/2` on the SSH client is the only trust-on-first-use path.
UI: "Pin host keys" (Hosts → Tools, all enabled hosts) and the diff page's per-host "Host key" dialog
(`SsmWeb.HostKeyDialog`, admin only, events `host-key-open|pin|accept|close`: pin, or accept a
changed key after typing the end of the new fingerprint). While a host is unpinned or ssm could not
get in yet (unchecked, auth failed, host key changed — not plain unreachable) its diff page shows the
"Connect" checklist (`SsmWeb.HostSetup`: pin, ssm's own key line for the connection user, read; the
last read error moves into it); "Create host" opens that page.
A host is changed in **one place**: its page's "Host settings" menu (`DiffLive.host_menu/1`; form and
texts in `SsmWeb.HostForm`; events `host-edit-open|validate|save|cancel`, `host-key-open`,
`host-toggle`, `managed-logins-open`, `host-delete` → back to `/hosts`), re-reading the host through
the scope. The unified Hosts list (`SsmWeb.HostList` on `/hosts` and legacy `/diff`) supports
"New host", opening hosts, connection tests, checks and sync. Keep host edits on the detail page (user decision 2026-12-13).

**State machines**: a host's status is one tagged value from `Ssm.HostStatus`
(`lib/ssm/host_status.ex`, pure): `:disabled | :unchecked | :synced | {:drift, missing, extra} |
:reachable | {:auth_failed, msg} | {:host_key_changed, msg} | {:unreachable, msg}`.
`derive(host, cache_entry, stored_check)` picks disabled, then this node's
`Ssm.Diffs.StatusCache` entry, then the stored `HostCheck`, else unchecked; `from_connection/1`
maps a connection test (`:reachable` = connected, keys not compared). Errors are tagged only
through `Ssm.Ssh.ErrorCode` codes. HostList and DiffLive render this value (DiffLive adds a
transient `:loading`); do not add another status shape in a LiveView. Status is dropped at the
context level: `Hosts.delete_host/1` (every delete path, jump cascade included) evicts cache
entries, `Hosts.update_host/2` calls `HostChecks.forget/1` (row + cache) when `disabled` changes.
The host-key pin is `Ssm.Hosts.PinState.of/1` (pure, read-only): `:unpinned` (no fingerprint),
`:preseeded` (fingerprint, no `host_key` yet), `:confirmed` (both, from a probe); only
`Ssm.Hosts.HostKeys` moves it.

**mctl API** (`/api/mctl/v1`): `MctlContract.Plug` from the path dependency
`mctl_contract` with `SsmWeb.MctlProvider`; own `ssm_` bearer tokens, own envelope.
Conformance test: `test/ssm_web/mctl_conformance_test.exs`. `POST /hosts` runs
`SsmWeb.Mctl.CreateHostJob`: it puts `ssm_public_key` (`Ssm.Ssh.OwnKey`, derived from
`SSH_KEY`) into the still-running job's result, then retries the probe/login with backoff
(`config :ssm, :mctl_login_wait`, 10 min) until mctl has authorized that key. Host summaries (C4,
`/host-summaries`, `/hosts/{id}/summary`) read `host_checks`, which `Ssm.Diffs.SyncScheduler`
refreshes every `SSM_SYNC_INTERVAL` through `Ssm.Diffs.HostChecks.sweep/1` (disabled hosts
are never touched and keep no row — disabling forgets it; the stored drift holds fingerprints and comments only).
Contract section 10: `DELETE /hosts/{id}` (refused for a jump host in use — `jump_via` cascades)
and people (`Ssm.People` matches operator by issuer+subject, SSH users and key comments by e-mail;
`SsmWeb.Mctl.People` offboards in the database only — authorizations, shared keys, operator;
the hosts are marked revocation pending and change at a user's next Sync, never from mctl).
`probe_ssh` (contract 0.5.0, `SsmWeb.Mctl.Probe` → `Ssm.Ssh.Probe`): TCP connect + first line only, directly
or via a jump host (`ErlangClient.banner_via/4`, `ssh -W`); refused ranges, 30/min per token, audited.

**Connect Mission Control** (US-API-09, `Ssm.Mctl.Connect`, `ssm_web/live/api_tokens_live.ex`,
`/settings/api-tokens`, admin only — checked on mount and in every event): an admin creates,
rotates or revokes the UI-managed service token `mission-control` (library module
`MctlContract.Connect` on the `ssm_` token store). The token is shown once together with
`SsmWeb.Endpoint.url()` (public URL, from `PHX_HOST`) and the `MCTL_CONNECTORS_FILE` snippet;
audit actions `mctl.connect.create|rotate|revoke` (type `auth`, never the token). The
env-managed `mission-control-env` token (`Ssm.Mctl.Boot`) is separate and never touched.

**Connect Orbit Monitor** (`Ssm.OrbitMonitor.Connect`, same page): service token `orbit-monitor`,
scope `read` only, create/rotate/revoke, audit `omon.connect.create|rotate|revoke`. It opens
`GET /api/export/checkmk` (`SsmWeb.CheckmkExportController`, pipeline `:service_token` →
`SsmWeb.Plugs.ServiceTokenAuth`: the contract library's auth step with `SsmWeb.MctlAuthHooks`, so the
same 401/403/429 and limits as `/api/mctl/v1`; a `read` token also reads the contract). Body: the
Orbit Dashboard export shape v1 from `Ssm.Diffs.CheckmkExport` — one instance per enabled host
(`name`/`host` = host name, never the address), one check `ssh_keys`: synced 0, drift 2,
`host_key_changed` 2, any other error 1 (stored fixed sentence), checked longer ago than 3 ×
`SSM_SYNC_INTERVAL` 3, never checked no check. Reads `HostChecks.export_rows/0` only, no SSH.

**Request paths**: UI — session cookie (htpasswd login) → LiveView. API — Bearer JWT
(`AuthPlug`) → controller → envelope `{success, data, error{code,message,details},
meta}`. SSH goes through the `Ssm.Ssh.Client` behaviour (mock in tests), never
`:ssh` directly in web code. Errors are tagged tuples, not exceptions.

## 2. Commands

```bash
just dev                 # dev server on :4000 (docker compose, live reload)
just verify              # THE quality gate: compile --warnings-as-errors + format --check-formatted + ExUnit
just test <path>         # subset: just test test/ssm_web/api/
just mix <task>          # any mix task inside the dev container
just up / down / logs    # production stack (docker/compose.yml)
just docker-run          # prod image on :8080 with scratch data under /tmp
```

CI has **no test/lint gate** — only secret scanning and Trivy. `just verify` on your
machine is the only quality gate that exists. Treat it as mandatory, not advisory.

## 3. Non-negotiable rules

1. **Every schema change ships an Ecto migration** in the same commit as the schema
   change, and every migration must work on BOTH a fresh DB and an inherited
   Diesel-/Alembic-era DB adopted by the baseline migration. Never hand-written DDL
   against a prod-shape DB.
2. **Every commit updates `CHANGELOG.md`** under `[Unreleased]`, Keep-a-Changelog
   sections, user-visible wording. (Releases 1.1.4–1.1.7 shipped empty because commits
   skipped this; it was backfilled by hand. Don't repeat that.)
3. **The `/api/v2` wire format is frozen**: envelope shape, field names, and the
   stable error codes are a compatibility contract with deployed API clients (and the
   old python stack's tokens). Changing any of it is a breaking change — ask first.
4. **Every SSH-touching code path checks `host.disabled` first** and honors the remote
   readonly markers (`.ssh/system_readonly`, `.ssh/user_readonly`).
5. **`just verify` passes before you call anything done.**
6. **Never `git commit --no-verify`.** Never weaken `.githooks/pre-commit` or
   `.secrets-whitelist` without explicit user approval.
7. **Versions are bumped only by `./release.sh`** (updates `VERSION`, rotates the
   CHANGELOG, tags, pushes; `mix.exs` reads `../VERSION`). Never edit version fields
   by hand.
8. **Work lands on `main`** in Conventional-Commit style: `<type>(<scope>): imperative
   subject` — types: feat, fix, refactor, docs, test, chore, perf, ci. No co-author
   trailers.
9. **No new dependency** in `phoenix/mix.exs` without asking. The JWT layer runs on
   OTP `:crypto` deliberately — no jose/joken. Exception (approved 2026-11-06,
   ADR-0011): `oidcc` for the OIDC web login, which brings `jose` transitively; use
   jose only through oidcc, never for ssm's own JWTs.
10. **No `IO.puts`/`IO.inspect` in production code paths.** Use `Logger`.

## 4. Conventions

- Contexts own all Repo access; LiveViews and controllers never call `Ssm.Repo`
  directly. Copy the shape of an existing context (`hosts.ex`) before inventing one.
- Failures are tagged tuples (`{:error, :host_not_found}`, `{:error,
  {:ssh_connect_failed, msg}}`) that map to stable API error codes in
  `ssm_web/api/errors.ex`. New failure modes get a new tagged atom + mapping there.
- New/changed API endpoint → contract test under `phoenix/test/ssm_web/api/`
  asserting `status`, `body["success"]`, envelope `data`/`meta`, and `error.code` —
  plus one unauthenticated 401 `AUTH_REQUIRED` test. The suite mirrors the old pytest
  contract suite's assertions; keep that discipline.
- SSH in tests: `MockClient` only. There is no real-network test in the suite.
- LiveView pages follow the existing house style: sortable tables via
  `ssm_web/table_sort.ex`, list/card toggles, theme-aware semantic classes (four
  themes × light/dark — check both when touching UI).
- `mix format` is enforced by `just verify`; run `just format` before committing.
- Runtime dependency changed (with user approval, rule #9) → `just notices`
  regenerates `THIRD-PARTY-LICENSES.md` + `sbom.cdx.json` in the same commit.
- Prefer extending an existing pattern over introducing a new abstraction. One
  precedent file is worth more than a better idea.
- Document what **is**, not what is planned. When you fix a stale doc statement, note
  it in the commit body.

## 5. Named mistakes — what you will get wrong here, and the rule that prevents it

1. **The Schema Drift.** Changing an Ecto schema module and calling it done. *Rule: no
   schema change without a migration in `phoenix/priv/repo/migrations/` in the same
   commit, verified against both fresh and legacy-adopted DBs.*
2. **The Silent Release.** Committing without a CHANGELOG entry; the release ships
   empty notes. *Rule: `CHANGELOG.md` is staged in every commit (rule #2).*
3. **The Envelope Break.** Returning a bare map or a free-form error string from an
   API controller. Clients switch on `error.code`, not messages. *Rule: envelope +
   stable codes via `ssm_web/api/envelope.ex` / `errors.ex` only.*
4. **The Legacy DB Amnesia.** Writing a migration that works on a fresh DB but crashes
   on an inherited Diesel-/Alembic-era DB. The baseline migration adopts those in
   place; later migrations must expect either origin. *Rule: test schema changes
   against a copy of a legacy snapshot (`./ssm.db`), not just a fresh dev DB.*
5. **The Real SSH Call.** Using `:ssh` in web code or writing a test that opens a
   connection. *Rule: web code speaks to the `Ssm.Ssh.Client` behaviour; tests use
   `MockClient`. Never test against real hosts — this repo's data references
   production machines.*
6. **The Disabled Host Bypass.** Adding an SSH operation that skips the `disabled`
   check or readonly markers. *Rule: every new SSH path refuses disabled hosts and
   readonly-marked targets — with a test proving it.*
7. **The Version Hand-Bump.** Editing `VERSION` or tagging manually. *Rule: only
   `./release.sh` (it prompts unless given `--yes`; never run it headless or unasked).*
8. **The Trusting-CI Fallacy.** Seeing green GitHub checks and assuming tests passed.
   CI runs security scans only. *Rule: quality is proven exclusively by local
   `just verify`.*
9. **The Ghost Stack.** Acting on stale artifacts of the Rust or Python/React eras:
   `Cargo.toml` or `pyproject.toml` references, Alembic commands, npm scripts,
   `backend/`/`frontend/` paths, v1 API shapes, `config.toml`. *Rule: the app is
   Elixir under `phoenix/`, the API is `/api/v2`, config is env vars
   (`config/runtime.exs`). Stale references get fixed or ignored, never obeyed.*
10. **The Whitelist Name Gap.** Assuming this file is exempt from the secrets hook.
    `.secrets-whitelist` lists `CLAUDE.md`, but what you actually edit and stage is
    `AGENTS.md` (CLAUDE.md is just the one-line import) — and AGENTS.md is **not**
    whitelisted. *Rule: keep secret-shaped strings out of this file; reuse the exact
    example values already present in the repo when documenting.*
11. **The Local-Toolchain Assumption.** Running `mix` on the host and hitting version
    drift (or missing Elixir entirely). *Rule: the toolchain is docker-only — always
    `just mix <task>` / `just test` / `just verify`.*

## 6. Quality bar per deliverable — checkable, not adjectives

### Any commit
- [ ] `just verify` exits 0 (compile with warnings-as-errors, format check, ExUnit).
- [ ] `CHANGELOG.md` staged with an entry under `[Unreleased]` in the correct section,
      written as what a user/operator would notice.
- [ ] Message matches `<type>(<scope>): <imperative subject>`; no co-author trailer.
- [ ] `git diff --staged` contains no new `IO.puts`/`IO.inspect`, no secrets, no
      commented-out code blocks, no version-field edits.
- [ ] If a schema module is in the diff, a `priv/repo/migrations/` file is too.

### API endpoint / feature
- [ ] Route behind `AuthPlug` (only `auth/login`, `auth/refresh`, and `/api/health`
      are public).
- [ ] Envelope on success incl. `meta.total` for lists; failures map to stable
      `error.code` values.
- [ ] Contract tests: 401 unauthenticated, happy path incl. envelope shape, each
      domain error (404/409) by `error.code`.
- [ ] SSH involved → disabled-host and readonly paths tested with `MockClient`.

### Database migration
- [ ] Works on a fresh DB AND on a legacy snapshot adopted by the baseline (copy
      `./ssm.db` over `phoenix/ssm_dev.db`, boot, verify).
- [ ] `down` works, or a comment explains why not.
- [ ] SQLite-compatible operations only; schema change + migration + CHANGELOG in one
      commit.

### UI change
- [ ] Follows an existing LiveView's patterns; checked in dark and light (and ideally
      across themes).
- [ ] No new dependency; formatted.

### Release (only when the user explicitly asks)
- [ ] Working tree clean; `[Unreleased]` non-empty; run `./release.sh patch|minor|major`
      interactively; report the new tag and the Actions run URL.

### Docs
- [ ] Describes current behavior (verified against code this session), not plans.
- [ ] Stale statements you found are fixed in the same commit and mentioned in its body.

## 7. When uncertain — exact escalation rules

**Stop and ask the user before:**
1. Any migration that drops or renames a table/column, or any operation on a database
   file that is not a throwaway test DB (includes `ssm.db` / `ssm_dev.db` files in the
   working tree — they contain real host data).
2. Changing the wire format of an existing endpoint (renaming/removing fields, changing
   types, changing an error code) — deployed clients depend on it.
3. Touching auth semantics: JWT claims/TTLs, htpasswd handling, session cookie config,
   which routes are public.
4. Adding a dependency to `phoenix/mix.exs`.
5. `./release.sh`, `git push`, tagging, or anything that triggers CI publishing.
6. `--no-verify`, editing `.githooks/`, or editing `.secrets-whitelist`.
7. Deleting or rewriting files you did not create this session (beyond the edit asked
   for).

**Proceed without asking:** anything reversible in the working tree that follows from
the request — code, tests, migrations (kept uncommitted until checks pass), refactors
within the conventions above, doc fixes.

**Conflict resolution:**
- Docs vs code → code wins; fix the doc in the same commit.
- Knowledge-graph output vs file contents → files win (the graph can lag).
- This manual vs an explicit user instruction → the user wins; note the deviation.

**Failure handling:**
- A verify gate fails on something you didn't touch → retry once; if it persists,
  report it verbatim and stop. Do not "fix" unrelated tests to get green.
- Two distinct fix attempts for the same failure both fail → stop, present both
  attempts and the error output, ask.
- Missing secret/credential/env value → ask; never invent or hardcode one.

## 8. Reference

**API** (all under `/api/v2`, plural resources): `hosts` (+ `/{id}/managed-logins`, `DELETE
…/{login}`), `users`, `keys`,
`authorizations`, `activity-log`, `diffs/{host_id}` (+ `/sync`),
`auth/{login,refresh,logout,me}`, `info`. Unauthenticated health probe at
`/api/health`. Envelope: `{success, data, error{code,message,details},
meta{total,page,page_size}}`.

**Error codes** (`ssm_web/api/errors.ex`): `AUTH_REQUIRED` 401, `INVALID_CREDENTIALS`
401, `VALIDATION_FAILED` 422, `{HOST,USER,KEY,AUTHORIZATION}_NOT_FOUND` 404,
`MANAGED_LOGIN_NOT_FOUND` 404, `RATE_LIMITED` 429 (failed-login lock, `Retry-After`), `HOST_DISABLED` 409, `SSH_READONLY` 409, `SYNC_RUNNING` 409 (`Retry-After`), `CONFLICT` 409, `SSH_CONNECT_FAILED` 502,
`INTERNAL_ERROR` 500.
Diff/sync outcomes (wire changes approved 2026-11-08): unreadable listing → 502
`SSH_CONNECT_FAILED`; partial sync (root-owned `user_readonly`) or host-wide readonly → 409
`SSH_READONLY`; own key (`SSH_KEY`) unavailable → 500 `INTERNAL_ERROR`; stored key row with control
characters → 422 `VALIDATION_FAILED`; host already syncing in `Ssm.Diffs.SyncRunner` (diff page,
"Sync all", another API call) → 409 `SYNC_RUNNING` + `Retry-After: 5`, nothing read, written or
audited — retry later. Two 409s on sync: `SYNC_RUNNING` = nothing done, `SSH_READONLY` = done
partly or refused by a marker. Each diff login carries an additive `notes` list
(`Ssm.Diffs.Notes`: `{kind, text, line}`, kinds `unsafe|revocation_blocked|readonly_ignored|
drops_host_restriction|invalid_stored_options|note`). Contract tests:
`test/ssm_web/api/diffs_api_test.exs`, `diff_notes_api_test.exs`.

**Auth quick test** (dev server):
```bash
TOKEN=$(curl -sX POST http://localhost:4000/api/v2/auth/login \
  -H "Content-Type: application/json" \
  -d '{"username":"admin","password":"your_password"}' | jq -r '.data.access_token')
curl -H "Authorization: Bearer $TOKEN" http://localhost:4000/api/v2/hosts
```
Access tokens live 15 minutes, refresh 7 days; token `type` claim prevents cross-use.
`JWT_SECRET` (32+ chars) signs both; `SESSION_KEY` is a legacy fallback name — same
secret as the python stack, so pre-cutover tokens keep working.

**Env vars** (env-only, read in `phoenix/config/runtime.exs`; python-stack names and
defaults preserved): `DATABASE_URL` (or `DATABASE_PATH`), `HTPASSWD`, `SSH_KEY`,
`SSH_KEY_PASSPHRASE`, `SSH_TIMEOUT`, `SSH_CONNECT_TIMEOUT`, `SSH_CONCURRENCY`,
`SSH_CHECK_SCHEDULE`, `SSH_UPDATE_SCHEDULE`, `SSM_SYNC_INTERVAL`, `SSM_SYNC_CONCURRENCY`, `SSM_REVOCATION_SYNC`, `SSM_KEY_FROM` (`Ssm.Ssh.KeyFrom`: `from=` on ssm's own key, lockout-guarded), `JWT_SECRET` (fallback `SESSION_KEY`),
`SECRET_KEY_BASE`, `LOGLEVEL`, `PORT`, `LISTEN`, `PHX_HOST`, `PHX_ALT_HOSTS` (extra UI names, `SsmWeb.Hosts`), `POOL_SIZE`,
`TRUSTED_PROXIES`, `MCTL_TOKEN_FILE`, `MCTL_TOKEN_SCOPES`, and the OIDC set read at boot by
`Ssm.OIDC.Config` (not runtime.exs): `OIDC_ISSUER`, `OIDC_CLIENT_ID`,
`OIDC_CLIENT_SECRET_FILE`, `OIDC_ROLE_CLAIM`, `OIDC_CUSTOMERS_CLAIM`, `OIDC_GROUPS_CLAIM`
(default `orbit_groups`), `OIDC_GROUPS_DEFAULT` (only `*`, see "Operator scope"), `OIDC_ROLE_MAP`,
`OIDC_LOGIN_LABEL`, `OIDC_SESSION_MAX_HOURS`, `OIDC_RP_LOGOUT`, `OIDC_LOGIN_HOSTS`
(`toolhost=idphost,…`, `Ssm.OIDC.LoginHosts`: login and RP logout started on a mapped ssm name
send the browser to that provider name; keys must be `PHX_HOST`/`PHX_ALT_HOSTS` names), `LOCAL_LOGIN`.

**Secrets protection**: run `./install-hooks.sh` after cloning (installs
`.githooks/pre-commit` secret scanner; other tools may overwrite
`.git/hooks/pre-commit` — reinstall if in doubt). Server side: GitHub secret scanning +
push protection + `security-scan.yml` (TruffleHog, GitLeaks, Trivy). Legitimate test
fixtures go into `.secrets-whitelist` as `VALUE:` entries or file globs.

**Release pipeline**: tag `v*.*.*` → `release-docker.yml` builds `phoenix/Dockerfile`
for amd64+arm64, pushes to Docker Hub + GHCR with `latest`/semver manifests and
creates a GitHub release. The image applies migrations on start.

**Known open wounds** (documented so you don't re-discover them; fix only when asked):
the python-era sweeps `SSH_CHECK_SCHEDULE`/`SSH_UPDATE_SCHEDULE` are read but not wired
to jobs — restoring them needs explicit sign-off (rewrite plan §8); the read-only periodic
key check is separate (`SSM_SYNC_INTERVAL`) and never writes to a host;
`.secrets-whitelist` still carries Rust- and Python-era
path entries (harmless, narrow — cleaning it needs user approval per rule #6);
`./ssm.db` at the repo root is the final snapshot of the python stack's data, kept as
the dev-DB import source (`just import-db`). Without `getent` (busybox) `script.sh` reads `/etc/passwd` with an exact awk field match
(`ENVIRON`, no regex). The listing (`get_ssh_keyfiles <login>…`) enumerates `getent passwd` and also looks
up each asked login by name — a directory user (LDAP/AD, SSSD without enumerate) is not enumerated;
diff, sync and `KeyRemoval` ask for theirs (`Diffs.asked_logins/1`: expected + managed logins;
`Diffs.keyfiles/3` drops `home_state` entries for writes). The host's SSH user is not asked.
Unmanaged key files: each listed login's entry carries `other_keyfiles` (`[{path, unsafe, keyfile}]`:
the other `AuthorizedKeysFile` paths of `sshd -T`, global settings only — Match blocks are not
applied — else OpenSSH's default incl. `authorized_keys2`; `%h %u %U %%` expanded; a link, special
or hardlinked file, or every file under an unsafe `~/.ssh`, is reported, not read) and
`keys_command` (`AuthorizedKeysCommand`). `LoginDiff.unmanaged` keeps only their key lines; the diff
page warns, `/api/v2` notes carry it as kind `note`, `SyncCheck` stores drift entries with
`unmanaged`/`unmanaged_keys` (labels only), `HostCheck.unmanaged?/1` drives the hosts filter
`unmanaged`, and such a login keeps "revocation pending" on a clean read. ssm never writes them.
Not covered: a login with only such a file and no `authorized_keys` is not listed. Known limitations of the `script.sh`
link checks: without perl and without `/proc` (FreeBSD/pfSense) the read side checks the entry
before and after it reads, so a user who swaps `authorized_keys` for a link and back in the
instant of the read could still get one read through it (perl or Linux `/proc` check the opened
file; the write side has no such window); without perl, a link swapped in at that instant is
opened (a device behind it sees the open). Without perl and `timeout(1)` a FIFO swapped in at that
instant can hang the listing until the SSH timeout. A `user_readonly` is trusted only in a
root-owned `~/.ssh`; a root-owned file that root itself left in such a directory is not checked
further (only ssm's keyfile header is recognised).
A user who symlinks their own `~/.ssh` blocks ssm's writes, and so the revocation, for that login
on purpose: it stays a visible "revocation blocked: unsafe ~/.ssh" (diff, periodic check, audit)
that staff must resolve on the host; ssm does not repair it. Grants (design, not fixed): a grant
names an SSH user, not a person or a key. An operator may create SSH users (with keys) that hold
no authorization yet; when someone with a wider scope later grants such an SSH user (claim
first, then wait), the keys planted beforehand reach every host of the grant's target. Check an
SSH user's keys before granting it.

**Knowledge graph**: `.claude/settings.json` hooks keep a `code-review-graph` index
(`.code-review-graph/`, gitignored) updated on every edit. The MCP server entry was
removed with `.mcp.json` — explore with Grep/Glob/Read; if graph output surfaces
anywhere, trust files over the graph on any disagreement.

**Skills**: `verify` (run the gate), `ship` (package a correct commit), `release`
(user-invoked only).

**History docs**: `docs/elixir-phoenix-rewrite.md` is the rewrite plan (historical,
kept for the record — its "SSM today" sections describe the deleted python stack).
