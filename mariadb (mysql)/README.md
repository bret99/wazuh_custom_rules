**A working configuration that ships MariaDB audit events — logins, DDL, DCL and DML — into Wazuh SIEM,
built on the built-in `server_audit` plugin and a hand-written decoder, without any third-party packages.**

</div>

MariaDB ships the Audit Plugin (`server_audit.so`) inside the stock `mariadb-server` package. It writes a
CSV log that Wazuh's out-of-the-box ruleset **does not understand**: the bundled `0378-mariadb_decoders.xml`
expects a syslog-prefixed variant (`^\d+\s+\S+,ip-`), and `0530-mysql_audit_rules.xml` only parses
Percona/McAfee JSON. This repository provides the missing pieces — plus every pitfall encountered on a real
RHEL 8-derived / MariaDB 10.11 / Wazuh 4.14.7 deployment.

---

## 🚨 Read this before you copy anything from a blog post

Almost every "MySQL audit for Wazuh" guide online is written for **Oracle MySQL Enterprise Audit**:
`INSTALL SONAME 'audit_log'`, `audit_log_format=JSON`, `audit_log_policy=ALL`. That plugin does not exist
in MariaDB, and its file is XML/JSON, not CSV. If you follow such a guide on MariaDB you get a plugin that
loads, an empty log, and rules that never fire.

| Blog post says | Reality on MariaDB |
| :--- | :--- |
| `INSTALL SONAME 'audit_log'` | Plugin is called `server_audit`, and it is **already installed** with `mariadb-server` |
| Config lives in `/etc/mysql/my.cnf` or `server.cnf` | RHEL-family MariaDB uses `/etc/my.cnf` + `!includedir /etc/my.cnf.d`, no `server.cnf` exists |
| `audit_log_format = JSON` | Format is CSV, hard-coded, no option exists |
| `audit_log_policy = ALL` | Option is `server_audit_events`, values are `CONNECT,QUERY,QUERY_DDL,QUERY_DML,QUERY_DCL,TABLE` |
| `log_format json` in Wazuh `localfile` | Must be `syslog`; JSON parsing would fail on every line |

---

## ✨ What you get

- **🔐 Authentication visibility** — `CONNECT`, `DISCONNECT`, `CHANGEUSER` and, most importantly, `FAILED_CONNECT` with the source IP and the MySQL error code.
- **🏗️ Schema changes (DDL)** — `CREATE` / `ALTER` / `DROP` / `TRUNCATE` / `RENAME`, with the database name, plus a separate higher-severity rule for DDL against `mysql.*` and `sys.*`.
- **👥 Account management (DCL)** — `GRANT`, `REVOKE`, `SET PASSWORD`, `CREATE USER`, `DROP USER`, `ALTER USER`, reported separately from schema DDL.
- **✏️ Data changes without the noise** — `UPDATE`, `DELETE`, `CALL`, `LOAD`. `SELECT` is not logged at all, and `INSERT`/`REPLACE` are dropped on the agent before they leave the host.
- **🧹 No log floods** — plugin-side user exclusion, agent-side regex filter, `logrotate` with `copytruncate`, a 30-day compressed history.
- **🧪 Verifiable** — every rule is reproducible with `wazuh-logtest` using the exact strings from a real deployment.

---

## 📋 Requirements

| Component | Version | Notes |
| :--- | :--- | :--- |
| MariaDB Server | 10.11 (any 10.4+) | `server_audit.so` is in the `mariadb-server` package |
| Wazuh manager | 4.14.x | decoders and rules live here, not on the agent |
| Wazuh agent | 4.14.x | only `localfile` + `restrict` |
| OS | RHEL 8 family (any derivative) | Debian path is `/etc/mysql/mariadb.conf.d/` |
| SELinux | any | `semange` is **not** required; the plugin writes to `/var/log/mysql` |

The plugin path is resolved from `plugin_dir` (default `/usr/lib64/mariadb/plugin` on x86_64 RPM builds).
Confirm it before you start:

```bash
mysql -e "SHOW VARIABLES LIKE 'plugin_dir';"
```

---

## 🚀 Quick Start

### 1. Create the MariaDB config file

The stock file in this repo is [`mariadb/wazuh-audit.cnf`](mariadb/wazuh-audit.cnf). On an RPM-based
MariaDB the only include point is `!includedir /etc/my.cnf.d`, and **only `*.cnf` files are read** —
`.bak`, `.preset` and `.rpmnew` are silently ignored.

```bash
sudo install -m 0644 -o root -g root mariadb/wazuh-audit.cnf /etc/my.cnf.d/wazuh-audit.cnf
```

Key lines, with the reasoning:

```ini
[mysqld]
plugin_load_add               = server_audit
server_audit_logging          = ON
server_audit_output_type      = file
server_audit_file_path        = /var/log/mysql/audit.log
server_audit_events           = CONNECT,QUERY_DDL,QUERY_DML_NO_SELECT,QUERY_DCL
server_audit_file_rotate_size = 100M
server_audit_file_rotations   = 0
server_audit_excl_users       = monitor_user,backup_user
server_audit_query_log_limit  = 1024
```

> **Why `QUERY_DML_NO_SELECT` and not `QUERY_DML`?**
> In `server_audit.c`, `SQLCOM_SELECT` maps to `EVENT_QUERY_DML`. Enabling `QUERY_DML` therefore logs every
> `SELECT` — on a busy high-traffic application database that is gigabytes per day of pure noise, and it is the
> single biggest reason people abandon MySQL audit in Wazuh. `QUERY_DML_NO_SELECT` covers
> `INSERT, UPDATE, DELETE, REPLACE, CALL, LOAD, DO` and skips `SELECT` entirely.

> **Why `rotations = 0`?**
> The plugin can rotate on its own (`audit.log.1 … .N`), but `wazuh-logcollector` only watches `audit.log`,
> and there is a window between `rename()` and the new file being opened where lines can be lost.
> With `0` the plugin never rotates, and `logrotate` does it with `copytruncate` — the inode is preserved,
> so the running server keeps writing without a restart.

### 2. Validate the config **before** restarting

`mariadbd` refuses to start on an unknown option, and the shipped systemd unit has `Restart=on-abort`
(not `on-failure`), so a typo leaves you with a dead database and no automatic recovery.

```bash
sudo my_print_defaults mysqld | grep server_audit
```

You must see all nine options echoed back. If one is missing, the file is not being read (wrong extension,
wrong directory, or a syntax error above it).

```bash
sudo systemctl restart mariadb
sudo mysql -e "SELECT PLUGIN_NAME, PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME='SERVER_AUDIT';"
sudo mysql -e "SHOW GLOBAL STATUS LIKE 'Server_audit%';"
```

Expected:

```
+--------------+---------------+
| PLUGIN_NAME  | PLUGIN_STATUS |
+--------------+---------------+
| SERVER_AUDIT | ACTIVE        |
+--------------+---------------+

+----------------------------+--------------------------+
| Variable_name              | Value                    |
+----------------------------+--------------------------+
| Server_audit_active        | ON                       |
| Server_audit_current_log   | /var/log/mysql/audit.log |
| Server_audit_last_error    |                          |
| Server_audit_writes_failed | 0                        |
+----------------------------+--------------------------+
```

> **`SHOW VARIABLES` is not the status check.** `server_audit_active`, `server_audit_current_log`,
> `server_audit_last_error` and `server_audit_writes_failed` are **status** variables. `SHOW VARIABLES`
> shows `server_audit_logging` — which is a *requested* value, not proof that logging actually works.

### 3. Generate a test event

```bash
sudo mysql -e "CREATE DATABASE IF NOT EXISTS audit_probe; DROP DATABASE audit_probe;"
sudo tail -5 /var/log/mysql/audit.log
```

```
20260110 20:10:16,db-node-01,root,localhost,57,58760,QUERY,,'SET GLOBAL server_audit_logging = ON',0
20260110 20:10:16,db-node-01,root,localhost,57,0,DISCONNECT,,,0
20260110 20:10:24,db-node-01,appuser,localhost,58,0,CONNECT,appdb,,0
20260110 20:10:24,db-node-01,appuser,localhost,58,58770,QUERY,appdb,'UPDATE accounts SET updated_at = NOW() WHERE id IN (388)',0
```

### 4. Set up rotation

```bash
sudo install -m 0644 mariadb/logrotate-mariadb-audit /etc/logrotate.d/mariadb-audit
sudo logrotate -d /etc/logrotate.d/mariadb-audit     # dry run, no changes
```

The distro's own `/etc/logrotate.d/mariadb` covers only `mariadb.log` and `slow.log` — `audit.log`
is **not** included there, so without this file it grows forever (and `rotations = 0` means the plugin
will not save you).

### 5. Configure the agent

Paste [`wazuh/agent-localfile.xml`](wazuh/agent-localfile.xml) into `/var/ossec/etc/ossec.conf`, inside
`<ossec_config>`:

```xml
<localfile>
  <log_format>syslog</log_format>
  <location>/var/log/mysql/audit.log</location>
  <restrict type="PCRE2">^(?!\d{8} \d\d:\d\d:\d\d,[^,]*,[^,]*,[^,]*,\d+,\d+,QUERY,[^,]*,'\s*(?:INSERT|REPLACE)\b)</restrict>
</localfile>
```

```bash
sudo /var/ossec/bin/wazuh-control restart
```

> `logcollector` runs as `root`, so `mysql:mysql 0640` on the audit file is fine — no group juggling,
> no `umask` changes. The `<restrict>` uses PCRE2 with a negative lookahead, anchored immediately after
> the opening quote: `UPDATE t SET note='INSERT INTO x'` is **kept**, only statements that actually start
> with `INSERT`/`REPLACE` are dropped. Several `<restrict>` labels are combined with AND, which is why a
> single lookahead is used instead of two blocks.

### 6. Install decoders and rules on the manager

```bash
sudo install -m 0640 -o root -g wazuh wazuh/decoders/mariadb_audit_decoders.xml /var/ossec/etc/decoders/
sudo install -m 0640 -o root -g wazuh wazuh/rules/mariadb_audit_rules.xml /var/ossec/etc/rules/
grep -R "10242[5-9]\|10243[0-4]" /var/ossec/etc/rules/ /var/ossec/ruleset/rules/ || echo "range is free"
sudo /var/ossec/bin/wazuh-control restart
```

Decoders and rules are compiled at `wazuh-analysisd` startup — editing the file alone changes nothing.

---

## 🧩 Log format

`server_audit` with `output_type = file` writes one CSV record per event, with **no separator inside the
date** and with `\t`, `\n`, `\'`, `\\` escaped as literals inside the quoted query:

```
TIMESTAMP,SERVER,USER,HOST,CONNID,QUERYID,OPERATION,DB,'QUERY',RETCODE
```

| Field | Example | Notes |
| :--- | :--- | :--- |
| `TIMESTAMP` | `20260110 20:10:24` | Local time, `%Y%m%d %H:%M:%S` |
| `SERVER` | `db-node-01` | Hostname recorded by the plugin |
| `USER` | `appuser` | MySQL user |
| `HOST` | `localhost` | Client host; falls back to the IP if the host name is empty |
| `CONNID` | `58` | Connection (thread) ID |
| `QUERYID` | `58770` | Plugin query counter; `0` for connection events |
| `OPERATION` | `QUERY`, `CONNECT`, `DISCONNECT`, `FAILED_CONNECT`, `CHANGEUSER` | Event type |
| `DB` | `appdb` | Current database; empty for `SET GLOBAL`, `SHOW`, unqualified sessions |
| `QUERY` | `'UPDATE accounts SET ...'` | Present only for `QUERY`; truncated to `server_audit_query_log_limit` |
| `RETCODE` | `0` | MySQL error code (`1045` = access denied) |

Connection events have three commas in a row where the query would be:

```
...,58,0,CONNECT,appdb,,0
...,57,0,DISCONNECT,,,0
```

That is not a bug, and it is why the decoder regex uses an optional group `(?:'(.*)'|)`.

---

## 🛠️ Rules

| ID | Level | Fires on |
| :--- | :--- | :--- |
| `102425` | 0 | Any well-formed audit record (base rule, no alert) |
| `102426` | 3 | `CONNECT` — successful login, with user and source IP |
| `102427` | **9** | `FAILED_CONNECT` — failed login, with user, IP and error code |
| `102428` | 0 | `DISCONNECT` / `CHANGEUSER` |
| `102429` | 6 | Any `QUERY` with `retcode != 0` (failed statement) |
| `102430` | 8 | DDL: `CREATE`/`ALTER`/`DROP`/`TRUNCATE`/`RENAME` |
| `102431` | **10** | DDL touching `mysql.*` or `sys.*` (child of 102430) |
| `102432` | 7 | DCL: `GRANT`/`REVOKE`/`SET PASSWORD` |
| `102433` | **9** | Account management: `CREATE`/`DROP`/`ALTER`/`RENAME USER` |
| `102434` | 3 | DML: `UPDATE`/`DELETE` |

Two design decisions worth knowing:

1. **102433 has a higher level than 102430.** `CREATE USER` also starts with a DDL verb, so both rules
   match. Wazuh keeps the higher-level match, and the event is reported as account management rather
   than as a schema change. Raising the level is cheaper than duplicating the exclusion logic in 102430,
   which cannot express "DDL and not CREATE USER" in a single `<field>`.
2. **Every "success" rule carries `<field name="mariadb.retcode">^0$</field>`, and 102429 requires
   `<field name="mariadb.operation">^QUERY$</field>` on top of `retcode != 0`.** Without the operation
   guard, a failed login (`FAILED_CONNECT, retcode 1045`) would also match the "failed statement" rule.
   Without the `retcode ^0$` guard, a failed `TRUNCATE` (`retcode 1064`) would match both 102429 and
   102430, and the higher level would win — hiding the fact that the statement failed.

Add your own detections on top; the decoded fields are:

```
mariadb.server, mariadb.user, mariadb.srcip, mariadb.connid,
mariadb.queryid, mariadb.operation, mariadb.db, mariadb.query, mariadb.retcode
```

---

## 🧪 Verification

Use the real strings from a deployment — hand-typed strings usually lose the quoting that the decoder
depends on.

```bash
printf '%s\n' \
"20260110 20:10:24,db-node-01,appuser,localhost,58,0,CONNECT,appdb,,0" \
"20260110 20:10:16,db-node-01,root,localhost,57,0,DISCONNECT,,,0" \
"20260110 20:10:24,db-node-01,appuser,localhost,58,58770,QUERY,appdb,'UPDATE accounts SET a=1',0" \
"20260110 20:11:00,db-node-01,appuser,localhost,70,60002,QUERY,appdb,'ALTER TABLE accounts ADD COLUMN z INT',0" \
"20260110 20:11:00,db-node-01,appuser,localhost,70,60003,QUERY,appdb,'TRUNCATE TABLE tmp_staging',1064" \
"20260110 20:11:00,db-node-01,baduser,192.0.2.10,71,0,FAILED_CONNECT,appdb,,1045" \
"20260110 20:11:00,db-node-01,appuser,localhost,70,60001,QUERY,appdb,'CREATE USER admin2',0" \
| sudo /var/ossec/bin/wazuh-logtest
```

Expected rule for each line, in order:

| Input | Rule | Level |
| :--- | :--- | :--- |
| `CONNECT` | 102426 | 3 |
| `DISCONNECT` | 102428 | 0 |
| `QUERY ... UPDATE` | 102434 | 3 |
| `QUERY ... ALTER TABLE` | 102430 | 8 |
| `QUERY ... TRUNCATE ...,1064` | 102429 | 6 |
| `FAILED_CONNECT` | 102427 | 9 |
| `QUERY ... CREATE USER` | 102433 | 9 |

Phase 2 must show all eight `mariadb.*` fields. If it shows only `name: 'mariadb-audit'` with no fields,
see the next section.

> `wazuh-logtest` bypasses `logcollector`, so an `INSERT` line will still be decoded there even though
> `<restrict>` would have dropped it in production. To test the filter, run a real `INSERT`/`UPDATE`
> against the database and check `archives.json` (with `logall_json` enabled) or the alerts index.

---

## 🩺 Troubleshooting

### Plugin is ACTIVE, but `Server_audit_active = OFF` and the log is empty

The plugin could not open the file. `server_audit.c` opens it as `open(path, O_APPEND|O_CREAT|O_WRONLY)`
under the `mysql` user; a file created by `root` is not writable, so `start_logging()` sets
`logging = 0` and deactivates itself. Symptoms: `PLUGIN_STATUS = ACTIVE`, `server_audit_logging = OFF`
in `SHOW VARIABLES`, zero-byte log, and an empty `Server_audit_last_error` if you only look at variables.

```bash
sudo stat -c '%n %U:%G %a' /var/log/mysql/audit.log    # must be mysql:mysql
sudo chown mysql:mysql /var/log/mysql/audit.log
sudo chmod 0640 /var/log/mysql/audit.log
sudo mysql -e "SET GLOBAL server_audit_logging = ON;"
```

If the file reappears as `root:root` after rotation, something other than the plugin recreates it —
check `sudo journalctl -u mariadb -b | grep -i audit`.

### CONNECT / DISCONNECT are not decoded, only the base rule fires

This is a Wazuh engine limitation, not a regex problem. In `src/analysisd/decoders/decoder.c` the loop over
regex-only children calls `return` as soon as the **first** child fails to match and has no `get_next`:

```c
if (!w_expression_match(nnode->regex, llog, &result, decoder_match)) {
    if (nnode->get_next) { child_node = child_node->next; ... continue; }
    return;   /* <- the second child is never tried */
}
```

So two children — one for `QUERY`, one for `CONNECT` — means a `CONNECT` line hits the `QUERY` regex,
fails, and stops. The fix used here is **one child with one regex** and an optional group for the query
field. If you add more event types later, extend that single regex instead of adding a sibling decoder.

### `configparser` / startup fails after editing the config

`mariadbd` will not start on an unknown option and `Restart=on-abort` does not catch it. Always run
`my_print_defaults mysqld` first. Check the error log at `/var/log/mariadb/mariadb.log`.

### Alert volume is still high

Tune in this order:

1. `server_audit_excl_users` — drop monitoring and backup accounts.
2. The agent-side `<restrict>` — add a second lookahead for noisy tables (`tmp_*`, `app_settings`, `job_queue`).
   Remember that multiple `<restrict>` labels are ANDed, so each must positively allow what the others allow.
3. Rule levels — set `level="0"` on `102434` if `UPDATE`/`DELETE` are too chatty for your environment.
4. `server_audit_query_log_limit` — lowering it from 1024 to, say, 256 shrinks every record considerably.

There is **no** per-database or per-table filter in the plugin; only `server_audit_incl_users` /
`server_audit_excl_users` exist.

### Manager warnings on startup: `not possible to overwrite 'if_group' value in rule '92910'`

Unrelated to this repository — these come from the stock ruleset (92910, 92151, 92057, 40101) and are
harmless. They appear in `wazuh-logtest` output and in `ossec.log`.

---

## 🧩 Project layout

```
mariadb/
  wazuh-audit.cnf              plugin options for /etc/my.cnf.d/
  logrotate-mariadb-audit      rotation for /etc/logrotate.d/
wazuh/
  agent-localfile.xml          <localfile> + <restrict> for the agent
  decoders/
    mariadb_audit_decoders.xml one parent, one child, one regex
  rules/
    mariadb_audit_rules.xml    rules 102425-102434
LICENSE                        MIT
```

---

## ⚠️ Limitations

- `SELECT` is never logged; that is the point of `QUERY_DML_NO_SELECT`, not a bug.
- `INSERT` / `REPLACE` reach the plugin and are filtered on the agent — they exist briefly on disk.
- `CALL` is recorded as a single statement; statements executed inside the procedure are not expanded.
- The plugin filters by user only, never by database or table.
- Query text is truncated (default 1024 characters); longer statements end mid-token.
- Timestamps are local time of the database host; no timezone is written into the record.
- `TABLE` events (`READ`/`WRITE` per table) are not enabled — they multiply volume several times over.
---
