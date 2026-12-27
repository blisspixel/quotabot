# Linux desktop first-use trial

Use an x86-64 Linux desktop with GTK 3 and the Ayatana AppIndicator runtime
library. On Debian or Ubuntu, install it before launching the bundle:

```bash
sudo apt install libayatana-appindicator3-1
```

Without AppIndicator (`libayatana-appindicator3.so.1`,
`libayatana-indicator3.so.7`, and `libayatana-ido3-0.4.so.0`), the executable
exits with status 127 before opening a window. See
[Desktop release bundles](DESKTOP-DISTRIBUTION.md#linux) for distribution notes.

Choose a new directory and run the following commands there. They download
the exact 0.11.22 desktop bundle and verify its checksum before extraction.
A provider login, installed quotabot CLI and Flutter SDK are unnecessary.

```bash
set -e
release=https://github.com/blisspixel/quotabot/releases/download/v0.11.22
asset=quotabot-linux-x64-desktop.tar.gz
curl -fLO "$release/$asset"
curl -fLO "$release/$asset.sha256"
sha256sum -c "$asset.sha256"
tar -xzf "$asset"
./quotabot --activity-study
```

Begin without reading the implementation, research notes or earlier reports.
Use the window to answer the two questions from what you see. The trial uses
synthetic data and shows a result after the second answer. The default uses
your system text scale. To choose larger text before your first attempt, add
`--text-scale=1.5` or `--text-scale=2` to the launch command.

Record the release, platform, text scale, input method, whether this was
your first exposure, and the correctness and elapsed milliseconds shown
for each task. Include where you hesitated or lost your place. Identify
whether a person or an outside agent operated the window. Keep repeats
separate. After finishing, return the observations to the organizer or
[issue #245](https://github.com/blisspixel/quotabot/issues/245).

## Organizer comparison on current source

Use one [source build](BUILDING.md) for both groups. The older pinned
download above only supports the original trial. Assign each first-time
participant to one command before they see the window. Balance the groups
by input method and scale. Keep the build, window size and scale fixed
within each comparison.

```sh
./quotabot --activity-study --route-only
./quotabot --activity-study
```

The first command hides the activity control during the route question.
Both groups get the same second question with the control available.
Record first-answer correctness and time for each question, the assigned
group, whether the table was opened during the first question, and any
lost focus. Keep incorrect answers in the results. Report correctness
alongside median time for correct answers in each group. Repeats and
automated runs cannot establish first-use performance.

No answers or results are saved. Share only the observation fields above.
The comparison measures the cost of offering the disclosure in this fixture.
It does not establish that activity explains a real account limit.
