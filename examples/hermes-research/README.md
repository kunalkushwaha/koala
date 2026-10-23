# Hermes research agent

A Koala example. It runs the [Hermes agent](https://github.com/NousResearch/hermes-agent)
as a research agent that you talk to in Slack:
- it searches the web and news, and can read X and Reddit in a browser;
- it keeps what it finds, with sources, in a knowledgebase on a volume;
- it answers with cited summaries, and saves reports you can ask for again.

It uses Hermes's desktop image: a screen and a browser in the VM, which you
see in your own web browser through a live view on your Mac. That is how you
sign in to sites yourself.

The full walk-through is the user guide's
[Example: a Hermes research agent](../../docs/user-guide/example-hermes-research.md).
It covers the Slack app, the model, signing in, and what is and isn't
enforced.

## Run it

```sh
cp -R "$(brew --repository kunalkushwaha/koala)/examples/hermes-research" ~/hermes-research
cd ~/hermes-research

koala secret set research-agent-slack-bot      # the bot token, xoxb-…
koala secret set research-agent-slack-app      # the app-level token, xapp-…
koala secret set research-agent-screen         # a password for the live view

koala create research-agent --template ./hermes-research.json \
  --set files="$PWD" --set slack-users=U0123ABC   # your Slack member ID(s), comma-separated
```

`koala create` shows the plan, asks before it changes anything, and asks for
your model provider's API key, which stays on your Mac.

- `--set model=M` picks another model; `--set origin=URL` another
  OpenAI-compatible provider.
- `--set sign-in=on` keeps a browser sign-in on its own volume. The agent
  can then act with that account: read the guide's
  [What is enforced](../../docs/user-guide/example-hermes-research.md#what-is-enforced)
  first.
- `koala template inspect ./hermes-research.json` lists every parameter.

Then send the bot a DM in Slack: "Summarize this week's coverage of …".

## Sign in to a site

Create the agent with `--set sign-in=on` to keep what you sign in to; with
the default, `off`, it is forgotten at the next restart. Then:

1. Take the screen. This starts it, gives you control (the agent's browser
   tools wait), and opens the agent's browser on it:

   ```sh
   koala exec --user hermes research-agent -- /opt/hermes/.venv/bin/python /opt/research/vm/screen.py signin
   ```

2. Open the live view on your Mac: <http://127.0.0.1:6082/vnc.html>. Sign in
   as `koala` with the password in `research-agent-screen`, and click
   **Connect**.
3. In the browser window that `signin` opened, go to the site and sign in
   with **the site's own username and password**.
   - Not "Sign in with Google" (or Apple): Google refuses sign-in in a
     browser that automation tools can control.
   - Don't use the **Browser** icon in the screen's dock: it starts a browser
     that sites see as automated. If you closed the window, run `signin`
     again.
   - To paste, use noVNC's side panel (its **Clipboard** box), then Ctrl+V.
4. Give control back. This closes the browser cleanly, so the sign-in is
   saved, and the agent can use it:

   ```sh
   koala exec --user hermes research-agent -- /opt/hermes/.venv/bin/python /opt/research/vm/screen.py done
   ```

`screen.py status` shows who has control. Use a separate account. Sites
decide for themselves whether to accept a sign-in from a new device: X, for
one, may "temporarily limit" logins after several attempts. Wait before
trying again; the agent doesn't work around it.

## Remove it


```sh
koala stop research-agent --wait && koala rm research-agent
koala volume rm research-agent-data            # the knowledgebase and Hermes's data
koala volume rm research-agent-browser         # browser sign-ins
koala policy rm research-agent-openai && koala credential rm research-agent-openai
koala secret rm research-agent-slack-bot && koala secret rm research-agent-slack-app && koala secret rm research-agent-screen
```

You need Koala 0.1.0-preview.11 or later, an OpenAI-compatible API key, a
Slack workspace where you can install an app, and about 6 GiB of memory and
18 GiB of disk free.

## Files

| File | What it is |
| --- | --- |
| `hermes-research.json` | The template: the VM, its volumes, secrets, broker policy and share, and the setup it runs in Hermes. |
| `vm/start.sh` | The VM's main command: it picks the browser profile, then runs the live view and the gateway (for Slack). |
| `vm/screen.py` | `signin`, `done` and `status`: the screen, and who controls it. |
| `vm/view_auth.py` | The live view's password check. |
| `slack-manifest.json` | The Slack app, made by Hermes (`hermes slack manifest`). |
| `skills/research-desk/SKILL.md` | How the agent researches, keeps the knowledgebase, cites, and reports. |
| `knowledgebase/INDEX.md` | The knowledgebase's first index. |
