# ContribBar

Your GitHub contribution graph in the macOS menu bar, plus your pull requests, CI runs and deploys.

<p align="center">
  <img src="docs/screenshots/year-dark.png" alt="ContribBar's Year tab in dark mode: a full-year contribution grid in a Liquid Glass panel" width="720">
</p>

| Today | 7 Days |
|---|---|
| <img src="docs/screenshots/today-dark.png" alt="Today tab: today's count with streaks and comparisons"> | <img src="docs/screenshots/week-light.png" alt="7 Days tab: bar chart of daily contributions"> |
| **30 Days** | **Settings** |
| <img src="docs/screenshots/month-light.png" alt="30 Days tab: bar chart with totals and best day"> | <img src="docs/screenshots/settings-light.png" alt="Settings: the GitHub CLI account and repos for CI and deploys, then which changes send a notification"> |

<sub>Screenshots show [@torvalds](https://github.com/torvalds)'s public contribution graph, loaded with the username option. The Settings and Work screenshots show the built-in demo data instead.</sub>

The menu bar shows today's count next to the last 7 days as little green squares. Click it for a Liquid Glass panel with four views:

| Tab | What you see |
|---|---|
| **Today** | Today's count, compared with yesterday and your 30-day average, plus current streak, longest streak and active days |
| **7 Days** | Bar chart with daily counts, total, average, active days and best day |
| **30 Days** | The same, over 30 days; hover over a bar for that day's details |
| **Year** | The familiar GitHub contribution grid; hover over any day for its count |

Switch the panel from **Daily** to **Weekly** and everything counts by week (Sunday to Saturday) instead, menu bar included, so one quiet day doesn't stand out against a good week:

| Tab | What you see when counting weekly |
|---|---|
| **This Week** | This week so far, compared with the same point last week and your 12-week average, plus streaks of active weeks |
| **12 Weeks** / **26 Weeks** | Bar chart of weekly totals, with total, average, active weeks and best week |
| **Year** | The year's grid with each week condensed into a single cell |

| Year, weekly | 12 Weeks |
|---|---|
| <img src="docs/screenshots/year-weekly-dark.png" alt="Year tab counting weekly: each week of the year as one cell"> | <img src="docs/screenshots/weeks-light.png" alt="12 Weeks tab: bar chart of weekly totals"> |

## Work: pull requests, CI and deploys

The switch in the panel's header flips between **Contributions** and **Work**. Work shows what's happening with your code right now, in three tabs:

| Tab | What you see |
|---|---|
| **Pull Requests** | Your open PRs, worst first (failing checks, then running, then passing), with review status and a Log button for failures; then PRs waiting on your review, longest-waiting first. A **Filter** menu picks what counts: authored by you, assigned to you, drafts, requested from you directly or from your teams, threads you're in, and only your chosen repos |
| **CI** | Workflow runs on your PR branches and on the default branches of your chosen repos: running, queued and today's failures. Running ones show the current step and an estimate (`~53 s left`) from the median of the workflow's recent successful runs; past that, `1m 10s over usual` |
| **Deploys** | Each environment's latest deploy, how far it's behind the default branch (one dot per commit, up to 6, then `+`), deploys in progress with an estimate, and deploys waiting for your approval |

| Pull Requests | CI | Deploys |
|---|---|---|
| <img src="docs/screenshots/work-prs-dark.png" alt="Pull Requests tab: your PRs with check status and review chips, then review requests"> | <img src="docs/screenshots/work-ci-light.png" alt="CI tab: running and queued runs with estimates, and a failed run with its step"> | <img src="docs/screenshots/work-deploys-dark.png" alt="Deploys tab: environments with drift dots, a deploy in progress and one waiting for approval"> |

<sub>These show the built-in demo data (`CONTRIBBAR_DEMO=1`), not a real account.</sub>

In Work mode the menu bar shows one dot per open PR of yours, up to 6, worst first (red failed, a spinner while running, green passed, a ring for no checks), then a countdown to whichever run or deploy finishes first (`⇡` marks a deploy, `+2` the others still running), then a blue count of things that need you: review requests and deploy approvals. In Contributions mode, a single glyph after the count says the same in short: failed, needs you, running or ready to merge.

**Notifications** (optional, per type in Settings) tell you when CI fails on your PR, your PR is ready to merge, changes are requested, someone requests your review, a deploy needs your approval, or (off by default) a deploy finishes. They fire only when something changes, never for what's already there when ContribBar starts. Clicking one opens it on GitHub. macOS asks for permission the first time Work loads.

Work is **read-only**: there are no re-run, approve or merge buttons. Everything links to github.com. Settings lets you hide Work entirely and choose which repos CI and Deploys watch, from those you own, collaborate on or reach through an organization you belong to (by default, up to 10 repos with workflows: the most recently pushed of those pushed to in the last 30 days). With more than 10 chosen, CI checks 10 of them per refresh, taking turns, so their runs can lag behind.

Other features:

- Works **without a token**: just enter a GitHub username.
- Uses your existing **GitHub CLI** login automatically if you have one.
- **Theme**: System, Light or Dark, using GitHub's own green palette in each.
- **Transparency** slider for the glass panel (Solid → Clear).
- Refreshes every 10 minutes, after your Mac wakes, and when you open the panel.
- Optional launch at login.

## Requirements

- **macOS 26 (Tahoe) or later**, which is needed for Liquid Glass.
- **Xcode 26 or later** (or its Command Line Tools) to build. No Xcode project is needed; it's a Swift package.

## Build and run

```sh
git clone https://github.com/graydeveloper01/contribbar.git
cd contribbar
./build.sh --open
```

`build.sh` compiles a release build, wraps it in `build/ContribBar.app` (a menu-bar-only app with no Dock icon), ad-hoc signs it, and with `--open` launches it. Look for the green squares in your menu bar.

To keep it, move the app into Applications:

```sh
mv build/ContribBar.app /Applications/
open /Applications/ContribBar.app
```

> ContribBar is distributed as source only. An app you build on your own Mac opens without any Gatekeeper warnings. A copy built elsewhere and downloaded isn't notarized, so macOS blocks it until it's approved under **System Settings → Privacy & Security → Open Anyway**.

### Development

```sh
swift build        # debug build
swift test         # unit tests for the pure logic (rollups, filters, estimates, menu bar, notifications)
swift run          # run from the terminal (Ctrl-C to quit)
```

`CONTRIBBAR_DEMO=1 swift run` fills Work and Contributions with sample data and never touches gh, the Keychain or the network. `CONTRIBBAR_DEMO=signed-out` and `CONTRIBBAR_DEMO=mismatch` show the setup checklist and the turned-off Work button instead.

Settings can be overridden for one run with launch arguments, which aren't saved: for example `swift run ContribBar -panelMode work -workTab CI -theme dark`.

Notifications only work from the built app (`./build.sh`). macOS refuses them to a bare executable such as `swift run`, so there Settings says so and nothing is posted.

## Connecting your GitHub account

Pick whichever suits you. Everything is in the panel's **Settings** (gear icon).

### Option 1: Username only (no setup)

Open Settings, type your GitHub username and press **Save**. ContribBar reads the same public contribution graph shown on your GitHub profile. No token or login is needed.

Limitations of this mode:
- Private contributions are only counted if you've enabled **"Include private contributions on my profile"** in your GitHub profile settings.
- Day boundaries follow GitHub's public graph, which may not match your local timezone, so "today" can roll over at a different hour.
- It reads github.com's HTML rather than an official API, so a GitHub page change could break it until the app is updated.

### Option 2: GitHub CLI (automatic)

If you use the [GitHub CLI](https://cli.github.com) and are signed in (`gh auth login`), ContribBar picks up its token automatically via `gh auth token`, so there's nothing to configure. It looks for `gh` in `/opt/homebrew/bin`, `/usr/local/bin` and `/usr/bin`, then asks your login shell where it is.

Only the github.com login is used. A GitHub Enterprise login in gh is ignored.

### Option 3: Personal access token

Create a [classic token](https://github.com/settings/tokens) with the `read:user` scope, paste it into Settings and press **Save**. It's stored in your macOS Keychain and takes priority over the GitHub CLI.

### Which source is used?

| Username set? | Token available (Keychain or `gh`)? | Result |
|---|---|---|
| No | Yes | Official API, the token's own account |
| Yes | Yes | Official API, that username's graph |
| Yes | No | Public profile graph |
| No | No | Prompts you to enter a username |

Settings always shows which source is active. The official API uses your local timezone for day boundaries.

If GitHub's API has trouble (server errors or query timeouts, which can happen with very active accounts), ContribBar retries twice. If it still fails, it shows the same account's public graph, marked "public graph" in the footer, and goes back to the API on the next refresh.

### The Work section

Pull requests, CI and deploys need the **GitHub CLI**, signed in with the `repo` scope so private repos are included. That's gh's default, so `gh auth login` is usually all it takes; if your login lacks it, run `gh auth refresh -s repo`. Until then, Work shows a short checklist. The username and token options above are for contributions only.

Work is turned off while Contributions shows a different account from gh's: a typed username for someone else, or a saved token that belongs to another account. Work always uses gh's account, so its PRs and runs would otherwise sit under someone else's name. Hover over the disabled Work button to see which setting to change. If the username you typed is your own, Work stays on.

## Privacy

- ContribBar only talks to `api.github.com` (with a token) or `github.com` (without one).
- Tokens you paste are stored in the macOS Keychain. The GitHub CLI token is read on each refresh and never stored. Work keeps gh's token in memory while it runs.
- Work reads your login and token scopes, your open pull requests and their checks, workflow runs and jobs, deployments and pending deploy approvals in your chosen repos, and your repo list for the picker. It never writes anything.
- Work refreshes about every 20 seconds while something it watches is in progress: checks on your PRs, any run in your chosen repos (other people's too), runs queued in the last 30 minutes, or a deploy. It refreshes every 5 minutes otherwise, plus when you open the panel. Data kept from an earlier refresh, because it failed or its repo is waiting for its turn, doesn't count. Its REST requests send ETags, so unchanged answers come back as `304 Not Modified`, which GitHub doesn't count against your rate limit. If GitHub's rate limit is hit anyway, Work pauses until GitHub says it may resume, and the footer shows when (`GitHub rate limit, resuming at 14:32`).
- Notifications are posted locally by macOS. Nothing goes through a server.
- There are no analytics and nothing else leaves your Mac.

## Project layout

```
Sources/ContribBar/
├── ContribBarApp.swift       App entry point
├── StatusController.swift    Menu bar item and the glass panel window
├── ContributionStore.swift   Refresh loop and choosing the data source
├── GitHubClient.swift        GraphQL API (token)
├── PublicContributions.swift Public profile graph (no token)
├── TokenStore.swift          Keychain and `gh auth token`
├── Models.swift              Days, weeks, streaks, stats
├── Palette.swift             GitHub greens and the menu bar icon
├── PopoverView.swift         Panel layout, header, footer
├── TodayView.swift  RangeView.swift  YearView.swift  SettingsView.swift
│
│   Work: pull requests, CI and deploys
├── GitHubCLI.swift           Finding gh, its token, login and scopes
├── WorkStore.swift           Availability, polling, Work's state, demo data
├── WorkClient.swift          GraphQL and REST with an ETag cache (+CI, +Deploys)
├── WorkModels.swift          PRs, check rollups, filters, availability
├── CIModels.swift            Runs, jobs, estimates, chosen repos
├── DeployModels.swift        Deployments, environments, drift, approvals
├── WorkMenuBarState.swift    What the menu bar shows in Work mode
├── WorkMenuBarIcon.swift     Drawing it
├── PullRequestGlyph.swift    The pull request icon (header switch, menu bar)
├── ContributionsIcon.swift   The contributions icon (header switch)
├── NotificationEvents.swift  Which changes become notifications
├── Notifier.swift            Posting them, and macOS permission
├── WebLink.swift             Opens only http(s) links from GitHub data
├── WorkView.swift  PullRequestsView.swift  CIView.swift  DeploysView.swift
├── WorkLockedView.swift  RepoPickerView.swift
├── WorkSettingsSection.swift  NotificationSettingsSection.swift
Tests/ContribBarTests/        Unit tests (`swift test`)
Resources/AppIcon.icns        App icon, copied into the bundle by build.sh
scripts/make-icon.swift       Draws the icon (`swift scripts/make-icon.swift` rewrites the .icns)
build.sh                      Builds ContribBar.app
```

## Contributing

Issues and pull requests are welcome. Please run `swift build` with no warnings and `swift test` before opening a PR.

## License

[MIT](LICENSE)
