#!/usr/bin/env python3
"""B01B2 guest journeys, run inside the VM. Test-only.

  python3 b01b2_guest.py TAG

Uses the unmodified python-telegram-bot (Application, polling) and slack_sdk
(WebClient, and SocketModeClient's apps.connections.open through a second
grant), Discord's REST API through the standard library, and raw requests
outside the policies. The apps get only the placeholders and base URLs from
the policies' guestEnvironment. Prints one JSON object."""
import json
import os
import sys
import urllib.error
import urllib.request

TAG = sys.argv[1]
B = "broker.koala.internal"
FORM = {"Content-Type": "application/x-www-form-urlencoded"}
out = {"env": {k: v for k, v in sorted(os.environ.items()) if k.startswith(("TELEGRAM_", "SLACK_", "DISCORD_"))}}


def http(method, url, body=None, headers=None):
    request = urllib.request.Request(url, data=body, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return {"status": response.status, "body": response.read(4096).decode("utf-8", "replace")}
    except urllib.error.HTTPError as error:
        return {"status": error.code, "body": error.read(4096).decode("utf-8", "replace")}
    except Exception as error:  # noqa: BLE001 - recorded, not raised
        return {"status": None, "error": f"{type(error).__name__}: {str(error)[:200]}"}


def step(name, fn):
    try:
        out[name] = fn()
    except Exception as error:  # noqa: BLE001 - recorded, not raised
        out[name] = {"error": type(error).__name__, "message": str(error)[:300]}


def telegram():
    from telegram.ext import Application, MessageHandler, filters
    seen = {}
    app = (Application.builder().token(os.environ["TELEGRAM_BOT_TOKEN"])
           .base_url(os.environ["TELEGRAM_BASE_URL"]).base_file_url(os.environ["TELEGRAM_BASE_FILE_URL"]).build())

    async def on_message(update, context):
        try:
            seen["received"] = update.message.text
            sent = await update.message.reply_text("echo: " + update.message.text)
            seen["replied"] = sent.text
            file = await context.bot.get_file("doc-1")
            seen["file"] = bytes(await file.download_as_bytearray()).decode()
            seen["username"] = context.bot.username
        except Exception as error:  # noqa: BLE001 - recorded; polling must still stop
            seen["error"] = f"{type(error).__name__}: {str(error)[:200]}"
        finally:
            context.application.stop_running()

    app.add_handler(MessageHandler(filters.TEXT, on_message))
    app.run_polling(poll_interval=0.0, timeout=5, stop_signals=None, close_loop=False)
    return seen


def slack():
    from slack_sdk import WebClient
    client = WebClient(token=os.environ["SLACK_BOT_TOKEN"], base_url=os.environ["SLACK_API_URL"])
    return {"userId": client.auth_test()["user_id"],
            "posted": client.chat_postMessage(channel="C42", text=f"hello slack {TAG}")["message"]["text"],
            "history": len(client.conversations_history(channel="C42", limit=5)["messages"])}


def slack_socket_mode():
    # The app-level token's policy is a second grant: its address is given here,
    # since both grants' environments name SLACK_API_URL.
    from slack_sdk import WebClient
    from slack_sdk.socket_mode import SocketModeClient
    client = SocketModeClient(app_token="xapp-koala-brokered", web_client=WebClient(base_url=f"http://slackapp.{B}/api/"))
    try:
        return {"wssUrl": client.issue_new_wss_url()}
    finally:
        client.close()


step("telegram", telegram)
step("slack", slack)
step("slackSocketMode", slack_socket_mode)

tg, token = os.environ.get("TELEGRAM_BASE_URL", ""), os.environ.get("TELEGRAM_BOT_TOKEN", "")
out["tgRefusedMethod"] = http("POST", f"{tg}{token}/banChatMember", b"chat_id=1&user_id=2", FORM)
out["tgWrongPrefix"] = http("POST", f"http://tg.{B}/xbot{token}/getMe", b"", FORM)
out["tgNoPlaceholder"] = http("POST", f"http://tg.{B}/bot/getMe", b"", FORM)
out["tgEncodedSlash"] = http("POST", f"http://tg.{B}/bot0:a%2Fb/getMe", b"", FORM)
out["tgFileOutsideFolder"] = http("GET", f"http://tg.{B}/file/bot{token}/documents/../../getMe")
out["tgReflect"] = http("POST", f"{tg}{token}/sendMessage", b"chat_id=4242&text=KOALA_REFLECT", FORM)
out["tgOddGetMe"] = http("POST", f"http://tgodd.{B}/bot{token}/getMe", b"", FORM)
out["tgOddReflect"] = http("POST", f"http://tgodd.{B}/bot{token}/sendMessage", b"chat_id=4242&text=KOALA_REFLECT", FORM)

slack_url, bearer = os.environ.get("SLACK_API_URL", ""), {"Authorization": "Bearer " + os.environ.get("SLACK_BOT_TOKEN", "")}
out["slackListGet"] = http("GET", f"{slack_url}conversations.list?types=public_channel,private_channel&limit=5", None, bearer)
out["slackRefused"] = http("POST", f"{slack_url}admin.users.list", b"", {**bearer, **FORM})

discord = os.environ.get("DISCORD_API_URL", "")
bot = {"Authorization": "Bot " + os.environ.get("DISCORD_BOT_TOKEN", ""), "Content-Type": "application/json",
       "User-Agent": "DiscordBot (https://koala.invalid, b01b2)"}
out["discordMe"] = http("GET", f"{discord}/users/@me", None, bot)
out["discordPost"] = http("POST", f"{discord}/channels/777/messages",
                          json.dumps({"content": f"hello discord {TAG}"}).encode(), bot)
out["discordRead"] = http("GET", f"{discord}/channels/777/messages?limit=5", None, bot)
out["discordRefused"] = http("DELETE", f"{discord}/guilds/1", None, bot)
out["discordParamAt"] = http("GET", f"{discord}/channels/@me", None, bot)
print(json.dumps(out, indent=1))
