<img src="../assets/EditorScripts_TimeTracker.png" alt="Time Tracker" width="100%">

# Time Tracker

Time Tracker records how long you spend on each DaVinci Resolve project. It runs in the background and saves your hours on your computer.

### Get the installer from the [latest release](https://github.com/oliwiergesla/editorscripts/releases/latest)

## Installation Guide

1. Download the EditorScripts 1.2 or later installer (the file ending in `-installer.lua`).
2. Open a project in **DaVinci Resolve Studio 20 or later** and drag the file onto the **Fusion** page.
3. Click **Install**, or choose **Custom Installation** to install just Time Tracker.

If you already have Time Tracker, run the new installer and restart Resolve to finish updating.

## Usage Guide

Open **Workspace → Scripts → EditorScripts → Time Tracker** and click **Enable Automatic Logging**. You can close the window and start editing. From then on, logging starts whenever Resolve opens. It records time while a project is open.

### Read your hours

Open Time Tracker again from the same menu. The first view shows this week’s hours by project. Expand a project to see its timelines. Use the arrows to move between weeks, or choose **Day**, **Month** or **All time**.

**Work** adds together **Active** and **Render**. Active includes editing and watching playback. Render counts even while you use another app. If you bill only for editing time, use the Active column.

After five minutes without input or playback, idle time counts from your last input. Time in another app or with the screen locked counts as away by default. Both **Idle** and **Away** are excluded from Work.

Click the **gear** to change the idle limit, choose whether other apps count as away, or show extra columns. For a daily timesheet, set **Group by** to **Day** and **Then by** to **Project**.

### Export a timesheet

Choose the period you want and click **Export CSV**. For a timesheet, leave only **time_summary** checked. Click **Export CSV** again, choose a folder and open the summary in Excel or Numbers. Hours are decimal, so `1.500` means 1 hour 30 minutes.

For more detail, select **time_rows** for individual stretches of time or **render_rows** for individual jobs. The summary already includes render time. An export can trail the window by up to 15 minutes while work is in progress.

### Delete time or merge projects

Set **Group by** to **Project**, then select rows in the table.

- **Delete** removes the selected projects’ or timelines’ logged time for the period on screen. Choose **All time** first to remove their full history.
- To combine entries for a renamed project, hold Command (Ctrl on Windows) and select both project rows. Click **Merge 2 Projects**, enter the name to keep and confirm. A merge covers all dates.

Both actions change your logs and ask for confirmation. The log folder keeps the original rows in `Deleted` or `Merged`. Restoring them is manual.

### Find your logs or turn tracking off

Logs are saved in **Documents → Resolve Time Tracker**. In Settings, click **Open** beside **Log folder** to see them. The files include project and timeline names, and render logs can include output paths.

To stop tracking, click **Disable** beside **Status**. Your existing hours are kept.

### If hours are missing

Open a project, then close and reopen the Time Tracker window to refresh your hours. Check **Settings → Status** if time is still missing.

- **Automatic logging is off** — click **Enable**.
- **Resolve is not answering scripts** — if this persists, go to **DaVinci Resolve → Preferences → System → General**, set **External scripting using** to **Local**, then restart Resolve.
- **The logger cannot write to the log folder** — reconnect the drive or check that Resolve has permission to write to the folder.

## Compatibility

DaVinci Resolve Studio 20 or later on macOS and Windows.

## License

[GPL-3.0](https://github.com/oliwiergesla/editorscripts/blob/main/LICENSE) © 2026 Oliwier Gesla
