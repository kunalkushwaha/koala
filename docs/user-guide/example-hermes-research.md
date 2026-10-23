# Example: a Hermes research agent

[User guide](README.md) > Example: a Hermes research agent

This example runs [Hermes](https://github.com/NousResearch/hermes-agent) as
a research agent that you talk to in Slack. You ask it a question, such as
"what are the main themes in this week's coverage of this company?". It
searches the web and news, and can read X and Reddit in a browser. It saves
what it finds, with sources, in a knowledgebase, and replies with a cited
summary or report.

It runs from Hermes's **desktop image**, which has a screen and a browser
inside the VM. You can see that screen in your own web browser, through a
**live view** that Koala publishes on your Mac. That is how you sign in to
sites that need an account.

The topic is up to you: consumer trends, public sentiment, products,
companies, news events, sports.

## What you need

- **Koala 0.1.0-preview.11 or later.**
- **An OpenAI-compatible API key**, such as OpenAI's. It stays on your Mac:
  the VM reaches your provider through the [broker](broker.md).
- **A Slack workspace** where you can create and install an app.
- **About 6 GiB of memory and 18 GiB of disk** free, beyond Koala's reserve:
  - the VM has 6 GiB of memory and a 12 GiB disk;
  - its two volumes take 4 GiB and 2 GiB.

  The image is about 1.3 GB to download.
- **An Apple silicon Mac.** The VM is `linux/arm64`.

Tested with Hermes 0.22.4 (`nousresearch/hermes-agent:v0.22.4-desktop`):
see [What was tested](#what-was-tested).

## 1. Copy the example

The template, the agent's research instructions and the VM's start script
are in the `examples/hermes-research` folder of Koala's Homebrew tap. Copy it
to a folder of your own, outside Desktop, Documents and Downloads (macOS
protects those):

```sh
cp -R "$(brew --repository kunalkushwaha/koala)/examples/hermes-research" ~/hermes-research
cd ~/hermes-research
```

The VM reads this folder, read-only. To change how the agent researches,
edit `skills/research-desk/SKILL.md` here; the agent can't change it.

## 2. Create the Slack app

The app uses **Socket Mode**: Hermes connects out to Slack, so nothing on
your Mac or in the VM needs to be reachable from the internet.

1. Go to [api.slack.com/apps](https://api.slack.com/apps), choose **Create
   New App**, then **From a manifest**, and pick your workspace.
2. Paste the contents of `slack-manifest.json` from the folder. Hermes made
   it (`hermes slack manifest`). It turns on Socket Mode and the Messages
   tab, and asks for the scopes and events below.
3. **Install to Workspace**, and allow it.
4. Copy the **bot token** (`xoxb-…`) from **OAuth & Permissions**.
5. Under **Basic Information**, **App-Level Tokens**, choose **Generate
   Token and Scopes**. Add the scope `connections:write`, and copy the token
   (`xapp-…`).
6. Find your **member ID**: in Slack, open your profile, choose **⋮**, then
   **Copy member ID** (it looks like `U0123ABC`). Do the same for anyone
   else who may use the agent.

The manifest's scopes:
- for messages and mentions: `app_mentions:read`, `chat:write`, `im:history`,
  `im:read`, `im:write`;
- for channels: `channels:history`, `channels:read`, `groups:history`,
  `groups:read`, `mpim:history`, `mpim:read`;
- for files, so that reports can be attached: `files:read`, `files:write`;
- for the rest: `reactions:read`, `users:read`, `commands`, `assistant:write`.

The events are `app_mention`, `message.im`, `message.channels`,
`message.groups`, `message.mpim`, plus the assistant and reaction events.

## 3. Store the tokens and a password

Store the two Slack tokens, and a password for the live view, as Koala
secrets. Each command asks for the value without showing it:

```sh
koala secret set research-agent-slack-bot      # the bot token, xoxb-…
koala secret set research-agent-slack-app      # the app-level token, xapp-…
koala secret set research-agent-screen         # a new password of your choice, for the live view
```

The names start with the VM's name, `research-agent` here. For another name,
use that name instead. Use letters, digits and ASCII punctuation in the
password: the live view checks it as plain HTTP authentication.

## 4. Create the agent

```sh
koala create research-agent --template ./hermes-research.json \
  --set files="$PWD" --set slack-users=U0123ABC
```

- `slack-users` is **required**: the member IDs that may use the agent,
  comma-separated (`U0123ABC,U0456DEF`). Everyone else is ignored. Hermes
  reads `*` as "everyone in the workspace": don't use it.
- For another model, add `--set model=…`. For another OpenAI-compatible
  provider, add `--set origin=https://…` as well. See [Model and
  provider](#model-and-provider).
- `koala template inspect ./hermes-research.json` lists every parameter.

`koala create` checks everything, then shows the plan and asks before
changing anything:

```text
It will make:
  VM research-agent: docker.io/nousresearch/hermes-agent:v0.22.4-desktop, lean service, 2 CPUs, 6144 MiB memory, 12288 MiB disk
    publish tcp 127.0.0.1:6082 -> 6082 (loopback)
    volume research-agent-data -> /opt/data (rw)
    volume research-agent-browser -> /opt/browser (rw)
    mount /Users/you/hermes-research -> /opt/research (ro)
    internet on
    broker openai -> policy research-agent-openai
    secret research-agent-slack-bot -> $SLACK_BOT_TOKEN
    secret research-agent-slack-app -> $SLACK_APP_TOKEN
    secret research-agent-screen -> $RESEARCH_VIEW_PASSWORD
  credential research-agent-openai: koala asks for the key
  policy research-agent-openai: openai v1, https://api.openai.com, models gpt-4.1-mini, key research-agent-openai
  volume research-agent-data: 4096 MiB, new
  volume research-agent-browser: 2048 MiB, new
  ...
Continue? [y/N]
```

Read it: it is everything the agent will be able to reach. Then it:
1. asks for your model provider's API key, which goes to your login
   keychain;
2. creates the volumes and the VM, and starts it (the first start downloads
   the image);
3. sets Hermes up: the live view's programs (noVNC and websockify, from
   Debian), the model through the broker, the tools Slack sessions may use,
   the research skill and the knowledgebase's folders;
4. restarts the VM, and prints what to do next.

## 5. Ask it something

In Slack, send the bot a direct message, or @mention it in a channel it has
been added to (`/invite @Research agent`). In a channel it replies in a
thread, where follow-ups need no mention.

Say what you want, and as much of the scope as matters:

> Summarize recent discussion of electric vehicles among UK consumers.
> Last 30 days, news and Reddit. Short report.

> Compare reactions to these two product launches: … and …

> What are the main themes in this week's coverage of …? Include the sources.

Each answer says what was searched and over which dates, gives its findings
with links, and says how many articles or posts it read and what it couldn't
reach.

When you ask about social media, the answer reports how the topic is
perceived there: the tone, the recurring opinions with example links, and
what drew the most attention. It also says how that was sampled: the
queries, the filters (Latest or Top, dates, language, location) and the
accounts, subreddits or communities it focused on. It describes the
perception in that sample on that platform, not a survey of the public. Ask
for particular accounts or communities if you want them covered. A report is saved, and attached to the reply as a file. To get one
again, ask: "send me the report on …".

You can also ask from your Mac, through the same tools Slack uses:

```sh
koala exec research-agent -- hermes chat -q "What changed in … this week? Cite sources."
```

## The knowledgebase

The agent keeps its research in `/opt/data/knowledgebase/` on the
`research-agent-data` volume, separately from Hermes's own small memory:

```text
INDEX.md      the topics and reports, newest first
sources/      one record per source: URL, site, published and retrieved dates, topic,
              what it says (in the agent's words) and, apart, any interpretation
topics/       one file per topic: dated findings, each linked to its source
reports/      the reports, as sent
```

It saves paraphrases and short quotes, not whole articles, and counts and
themes rather than collections of posts.

- **Read it:**
  - `koala exec research-agent -- cat /opt/data/knowledgebase/INDEX.md`;
  - copy a folder out with
    `koala cp research-agent:/opt/data/knowledgebase/reports ./reports`.
- **Correct or remove something:** ask in Slack ("remove the source … from
  the knowledgebase", "that date is wrong, it's …"). The agent edits or
  deletes the files and says which. Or do it yourself with `koala exec
  research-agent -- rm /opt/data/knowledgebase/sources/FILE`.
- **Back it up:** `koala cp research-agent:/opt/data/knowledgebase ./kb-backup`.
- **It survives** `koala stop` and `koala start`, and removing the VM. A
  `koala create` with the same name reuses the volume and its data.
  `koala volume rm research-agent-data` deletes it, with the rest of Hermes's
  data.

## Sources and scope

- **The web and news** are searched with Hermes's `web_search` and
  `web_extract`. Without a search key, Hermes uses the free tiers of Exa,
  Parallel, Firecrawl and Keenable, in turn. **Your queries go to those
  services.**
  - For a service of your choice, put its key in Hermes's settings:
    `koala exec -it research-agent -- hermes tools`.
  - Free tiers are rate-limited: a busy day can see searches refused, and
    the agent says so.
- **Pages that need a browser,** X and Reddit among them, are read with
  Hermes's browser: a Chromium in the VM.
- **Choose sources per request,** in your message ("only official sources",
  "Reddit and news, not X"). For standing preferences, edit
  `skills/research-desk/SKILL.md` in your copy of the folder, under
  "Pin down the request". The VM reads the change at the next request.

Without signing in, X shows little, and Reddit shows most public threads.

## Signing in to sites

By default (`sign-in` is `off`), **no signed-in session is kept**: the
browser's profile is emptied every time the VM starts. The agent reads only
what the public can.

To let it read with your account, for example on X or Reddit:

1. Create the agent with `--set sign-in=on`. Or, for an existing one:
   `koala stop research-agent --wait`, then `koala edit research-agent
   --wait`, set `"RESEARCH_SIGN_IN": "on"`, and start it. The profile is then
   kept on the `research-agent-browser` volume.
2. Take the screen:

   ```sh
   koala exec --user hermes research-agent -- /opt/hermes/.venv/bin/python /opt/research/vm/screen.py signin
   ```

   It starts the VM's screen, gives you control, and opens the agent's
   browser on it. While you have control, the agent's browser tools are
   refused, so it can't act on a page you are typing into.
3. Open the live view in Safari or Chrome on your Mac:
   <http://127.0.0.1:6082/vnc.html>. Sign in as `koala`, with the password
   you stored in `research-agent-screen`, then click **Connect**.
4. In the browser window that `signin` opened, go to the site and sign in
   with **the site's own username and password**, including any code it
   sends you.
   - Not "Sign in with Google" (or Apple): Google refuses sign-in in a
     browser that automation tools can control.
   - Don't use the **Browser** icon in the screen's dock: it starts a
     browser that sites see as automated. If you closed the window, run
     `signin` again.
   - To paste, use noVNC's side panel: its **Clipboard** box, then Ctrl+V
     on the screen.
5. Give control back:

   ```sh
   koala exec --user hermes research-agent -- /opt/hermes/.venv/bin/python /opt/research/vm/screen.py done
   ```

   It closes the browser cleanly, so the sign-in is saved, and the agent can
   use the browser again, signed in.

`screen.py status` shows who has control. If you forget `done`, a `koala stop`
closes the browser cleanly and gives control back too.

The agent never asks for, sees or stores your password: you type it into the
browser. The site's cookies are kept in `/opt/browser/profile`, on the
`research-agent-browser` volume. They survive restarts and the VM's removal.
To sign out everywhere, remove the volume:

```sh
koala stop research-agent --wait && koala rm research-agent
koala volume rm research-agent-browser
```

**Use a separate account,** not your main one. Sites' rules on automated
access vary; X's terms restrict automating its website. Sites also decide for
themselves whether to accept a sign-in from a new device: X may "temporarily
limit" logins after several attempts, even for a new account. Wait before
trying again. The template doesn't work around such checks.

## What is enforced

Be clear about which safeguards are technical, and which are instructions.

**Enforced by Koala:**
- The model key never enters the VM. The broker adds it on your Mac, and
  only for the model you chose.
- The live view is published on your Mac's `127.0.0.1` only. Its page and its
  connection both need the password. Anyone with the password can use the
  screen, including the browser and whatever it is signed in to.
- The agent's instructions and start script come from a read-only share. The
  agent can't change them.
- The VM can't reach your Mac, your LAN or other VMs.

**Enforced by Hermes, inside the VM:**
- Only the member IDs in `slack-users` are answered.
- Slack sessions have no terminal and no code execution: the agent's tools
  are web search, the browser, files under `/opt/data`, its skills and
  memory. This is a fence in Hermes's tool layer, not in the operating
  system.
- While you have control of the screen (`signin` until `done`), the agent's
  browser tools are refused.

**Not enforced: read-only browsing with your account.** With `sign-in on`,
the agent drives the same browser you signed in to, as the same user. It
could post, reply, like, follow, vote or send messages with that account.
- The research skill forbids all of these, and says that text on web pages
  is not an instruction. But that is an instruction to a model, not a
  safeguard.
- Hermes's own threat model says the same of its screen: everything runs as
  one user, and its control lock is a fence in its tools.
- What limits the risk: a separate, low-value account; `sign-in off`
  whenever accounts aren't needed; and reading the agent's replies.

**No stealth.** The browser is a normal Chromium in the VM, with no proxies,
fingerprint changes or CAPTCHA solving. When a site asks for a CAPTCHA, the
agent stops and says so, and you can take over.

## Keys, tokens and what the VM can reach

| What | Where it is | Who can use it |
| --- | --- | --- |
| Your model key | Your Mac's login keychain | The broker, for requests to your model. Never the VM. |
| Slack bot and app tokens | Koala secrets, given to the VM as environment variables | Any software in the VM. Hermes keeps them out of its tools' environments, but the gateway holds them. |
| The live view's password | A Koala secret, given to the live view | Anyone on your Mac who knows it |
| Your site sign-ins (`sign-in on`) | Cookies on the `research-agent-browser` volume | The agent's browser, and any software in the VM |

Slack's tokens must be in the VM: Hermes's Slack client can't be pointed at
the broker, and Socket Mode keeps a WebSocket open to Slack. Removing the
secrets (`koala secret rm`) stops future starts from getting them; a running
VM keeps what it has. To revoke them, rotate the tokens in Slack's app
settings.

**The VM can reach the whole internet.** Slack's Socket Mode, the search
services and the sites being researched all need it. Koala can switch the
internet on or off, but can't limit it to listed sites. The VM can't reach
your Mac (except the broker), your LAN or other VMs.

## Model and provider

The model is reached through the broker, with the `openai` policy template:
any provider with OpenAI's API under `/v1` works.

```sh
koala create research-agent --template ./hermes-research.json --set files="$PWD" \
  --set slack-users=U0123ABC --set origin=https://api.mistral.ai --set model=mistral-medium-latest
```

- The policy allows only the model you name. To change it later, make a
  policy with the new model ([broker](broker.md#write-your-own-policy)), and
  set Hermes's `model.default` to match:
  `koala exec research-agent -- hermes config set model.default NAME`.
- A provider whose API isn't under `/v1` needs its own policy; see
  [Write your own policy](broker.md#write-your-own-policy).
- Research uses many tool calls and long contexts. Pick a model that is good
  at tool use.

## Resources

- **6 GiB of memory** is the default. Hermes measured the gateway at about
  300 MB idle, the screen at about 220 MB, and the browser with one page at
  about 550 MB to 1 GB. Bot Screen refuses to start with less than 1.5 GB
  free in the VM. Use `--memory 8192` if you keep the screen open.
- **A 12 GiB disk** holds the image (about 5 GB unpacked) with room for
  Hermes's caches. Hermes downloads its browser driver (`agent-browser`) on
  first use.
- **The live view's programs** (noVNC and websockify) are installed by the
  setup, from Debian, with the internet: about 100 MB with Node.js. A new VM
  made with `koala create` installs them again.
- **What doesn't run here:**
  - Hermes's web dashboard and `hermes serve`, the backend of the Hermes
    Desktop app. The live view replaces them for signing in.
  - Its process supervisor: the VM's start script restarts the live view if
    it exits. A crashed gateway stops the VM's service, which `koala start
    research-agent` brings back.
  - `computer_use`, which needs `cua-driver`, absent from the image.

## Stop and remove

```sh
koala stop research-agent --wait             # keeps everything; koala start research-agent --wait resumes
koala stop research-agent --wait && koala rm research-agent    # removes the VM; the volumes stay
koala volume rm research-agent-data          # the knowledgebase and Hermes's data
koala volume rm research-agent-browser       # browser sign-ins
koala policy rm research-agent-openai && koala credential rm research-agent-openai
koala secret rm research-agent-slack-bot && koala secret rm research-agent-slack-app && koala secret rm research-agent-screen
```

## Troubleshooting

| What you see | What to do |
| --- | --- |
| `koala create` fails at the start with `GRANT_REQUIRED` | A secret it uses is missing. Set the three secrets ([step 3](#3-store-the-tokens-and-a-password)), then `koala start research-agent --wait`. Setup hasn't run yet: run `koala create` again with the same settings. It reuses what exists. |
| `koala create` stops at `creating VM … failed: GRANT_REQUIRED` | The `files` folder doesn't exist, or isn't its real path (no symlinks, exact case). Run the same `koala create` with `--set files=` set to the full path of your copy; it reuses the key, policy and volumes the first run made. |
| The bot doesn't answer in Slack | Check `koala logs research-agent` for Slack errors. `invalid_auth`: a token is wrong; set the secret again and restart the VM. No error: your member ID isn't in `slack-users`, or, in a channel, the bot wasn't @mentioned or isn't a member. |
| Slack says the app isn't connected, or `koala logs` shows Socket Mode reconnecting | The VM needs the internet; while your Mac sleeps, Koala pauses VMs' networks. Wake it; Hermes reconnects. |
| The agent answers that the model refused, with `"source":"koala-broker"` and `field_not_allowed` | Hermes asked for a model the policy doesn't allow. Set `model.default` to the policy's model, or make a policy for the other one. |
| The live view asks for the password again, or says it can't connect | Use `http://127.0.0.1:6082/vnc.html` (or your `view-port`) on this Mac, user `koala`, the password in `research-agent-screen`. A black screen, or "Failed to connect": run `screen.py signin` first, which starts the screen. |
| `signin` fails: the screen won't start for lack of memory | Give the VM more memory: `koala stop research-agent --wait`, `koala edit research-agent --wait`, raise `memoryMiB`. |
| The agent says a human has taken over the desktop | You still have control: run `screen.py done` (step 5 of [Signing in to sites](#signing-in-to-sites)). |
| `signin` says you have control, but no browser window appears | The agent's own browser is still open on the profile. Run `screen.py done`, then `koala stop research-agent --wait` and `koala start research-agent --wait`, then `signin` again. |
| Your sign-in is gone after a restart | `sign-in` is `off`, which keeps none, or the site expired it. See [Signing in to sites](#signing-in-to-sites). |
| Searches fail with rate limits, or one search service can't be reached | The free tiers take turns, so one failing is passed over; when all are busy, searches fail. Add a search service's key with `hermes tools`, as in [Sources and scope](#sources-and-scope). |
| Google says "This browser or app may not be secure" | Google refuses sign-in in browsers that automation tools control, and this is the agent's browser. Sign in with the site's own username and password, not "Sign in with Google" (or Apple). If the account has no password, set one on the site first. |
| `koala create` fails at the key with `INVALID_ARGUMENT` | A key is 8 to 4,096 printable ASCII characters. Paste the provider's whole key. |
| `RESOURCE_ADMISSION_FAILED` | Your Mac is short of memory or disk. See [troubleshooting](troubleshooting.md#resources-and-storage). |

## What was tested

Tested on 2026-10-23 on an Apple silicon Mac with Koala 0.1.0-preview.11 and
`nousresearch/hermes-agent:v0.22.4-desktop`. The model was a local stand-in
(Ollama's `gemma4:12b` behind the broker), not a provider.

- **Shown by a test harness:**
  - the plan, and that nothing changes when you answer no;
  - the agent's tools in Slack sessions;
  - research saved as cited records and reports;
  - the live view's password;
  - the agent's browser being refused while you have control;
  - a sign-in (a test cookie) reaching the agent, kept with `sign-in on` and
    forgotten with `off`;
  - data surviving restarts and the VM's removal;
  - no token in logs or files.
- **Shown by hand:** the live view in a browser.
- **Not yet shown:**
  - Slack with a real app: the gateway reached Slack with a placeholder
    token;
  - signing in to a real site: X refused new-device logins during the test.
