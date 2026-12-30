# Collect browsing history

Windows hosts

1. copy create_scheduled_tasks.bat, systeminfo.vbs, systeminfocollect.bat to target host
2. download sqlite3.exe to the folder with files from point 1
3. run with high privileges cmd.exe
4. enter the folder with files from point 1
5. run .\create_scheduled_tasks.bat
6. run .\create_clear_browsing_history.bat (optionally) # to prevent big history file creation (clear history files after every logon)

One may use centralized method to run those ones (KSC for instatnce).

On Wazuh manager:

make Wazuh agents group called as one like and add the next lines to agent.conf:

```xml
<agent_config>
  <syscheck>
      <directories check_all="yes" report_changes="yes" realtime="yes">C:\tools</directories>
      <directories check_all="yes" report_changes="yes" realtime="yes">C:\Windows\systeminfo.vbs</directories>
      <directories check_all="yes" report_changes="yes" realtime="yes">C:\Windows\systeminfocollect.bat</directories>
      <directories check_all="yes" report_changes="yes" realtime="yes">C:\Windows\Temp\SystemInfoCollect\*_history.json</directories>   
  </syscheck>
  <localfile>
      <location>C:\Windows\Temp\SystemInfoCollect\*.json</location>
      <log_format>json</log_format>
  </localfile>
</agent_config>
```

Linux hosts

Copy the following files from `browsing_history/` to the target host (into one directory):

* `install_all.sh`
* `install_dependencies.sh`
* `install_browser_history_service.sh`
* `systeminfocollect.py`
* `clear_browsing_history.sh`
* `remove_browser_history_linux.sh` (optional, for uninstall)
* `uninstall_all.sh` (optional, for uninstall)

Then run as root:

```bash
chmod +x *.sh
sudo ./install_all.sh
```

The installer:
* installs `python3`, the Python `sqlite3` module and `sqlite3` CLI;
* installs the collector to `/opt/systeminfocollect`;
* creates an hourly `systeminfocollect.timer` (or cron job if systemd is absent);
* enables daily log cleanup at 03:30 (state/watermarks are preserved);
* performs the first collection into `/var/log/systeminfocollect.json`.

Check:

```bash
sudo systemctl status systeminfocollect.timer
sudo cat /var/log/systeminfocollect.json
sudo tail -n 20 /var/log/systeminfocollect.log
```

The collector is incremental: on the first run it takes only visits made during the last 60 minutes (`SIC_LOOKBACK_MIN`), then collects only new visits newer than the saved watermark. Supported browsers include Firefox-family and Chromium-family browsers, including Chromium-GOST.

Re-running `sudo ./install_all.sh` over an existing installation is safe: `/var/lib/systeminfocollect/state.json`, `/var/log/systeminfocollect.json` and the log are preserved; only the collector files and systemd units are updated.

Uninstall:

```bash
sudo bash /opt/systeminfocollect/uninstall_all.sh
```

One may use centralized method to run those ones (KSC for instatnce).

On Wazuh manager:

make Wazuh agents group called as one like and add the next lines to agent.conf:

```xml
<agent_config>
  <syscheck>
      <directories check_all="yes" realtime="yes" whodata="yes">/opt/systeminfocollect</directories>
      <directories check_all="yes" realtime="yes" whodata="yes">/var/log/systeminfocollect.json</directories>
  </syscheck>
  <localfile>
     <location>/var/log/systeminfocollect.json</location>
     <log_format>json</log_format> 
  </localfile>
</agent_config>
```

One actually may get concrete user browsing history for concrete period of time using (from Wazuh Indexer node by default):
```
python3 systeminfocollect.py
```
