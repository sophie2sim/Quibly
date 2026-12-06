Team member list: Sophie Sim, Jennifer Zhou


# Quibly

Quibly brings event questions, owner-reviewed replies, and FAQs into shared workspaces. It runs locally with Python or online with Supabase email/password accounts and a static website. The older Gmail extension is retained as a separate personal reply-library prototype.

## Start the dashboard and API

From this folder, run:

```bash
python3 server.py
```

Open <http://127.0.0.1:8766>, create an account, then create an event workspace or
join with an invite code. With empty Supabase config, accounts and events stay
locally under ignored `data/`. To share events across computers for free, follow
[`supabase/SETUP.md`](supabase/SETUP.md), configure `web/supabase-config.js`, and
apply [`supabase/workspaces.sql`](supabase/workspaces.sql).


## Legacy Gmail extension (separate from event workspaces)

1. Keep `server.py` running.
2. In Chrome, open `chrome://extensions` and switch on **Developer mode**.
3. Select **Load unpacked** and choose this project's `extension` folder.
4. Open or refresh Gmail. Open an email to see a saved answer when the question wording is a strong match.
5. Use **Prepare reply** to put the answer in Gmail's reply box, then review and send it yourself.
6. Sign in to the extension with the same email and password. With Supabase configured, the extension reads the account's cloud replies directly.

The extension checks the latest visible Gmail message against active rules. Its default mode prepares a draft only. The extension popup has an opt-in **Auto-send strong matches** switch. Auto-send requires a stronger wording match, sends at most once for the same visible message, and depends on Gmail's page structure; keep draft mode on until you've reviewed its behavior.

## Current MVP limits

- The legacy extension supports Gmail in Chrome. Event workspace chat works directly on the website.
- Local mode stores data only on this computer. Supabase cloud mode requires a project, provider setup, database schema, and static hosting; those account-specific settings are not included in this repository.
- Google sign-in is wired for the website. The extension supports cloud email/password sign-in; Google sign-in inside the extension is not enabled yet.
- Confirmation email delivery to arbitrary customer addresses requires custom SMTP configuration in Supabase. Do not expose the local API to the public internet or store sensitive customer data in local prototype mode.
- Matching uses lightweight word overlap. Review suggested replies before enabling auto-send; Gmail DOM changes can also affect reply insertion.

## Project layout

- `server.py` — local API and static web server
- `web/` — event workspace website
- `extension/` — Chrome Manifest V3 extension for Gmail
- `data/rules.json` — local rules database created on first save

## Event workspaces

The dashboard now centers on event workspaces. Start `python3 server.py`, open
http://127.0.0.1:8766, and sign in or create a local account.

- **My Workspaces:** create a workspace with an event name and description. Share its invite code.
- **Joined Workspaces:** join an event using its code. Chat shows your own questions and the event owner's approved replies. Other attendees cannot read your private chat.
- **Owner inbox:** write an answer, review it, and select **Approve & send**. Each approved answer becomes a saved suggestion for matching questions in this event. Suggestions remain private drafts until approved; unanswered questions never receive an invented answer.
- **FAQ:** an answered question appears after eight matching submissions from at least two distinct accounts. Repeated submissions by one person alone do not qualify. Matching ignores case, punctuation, and whitespace; paraphrases are not merged in this version.
- Updates are polled every five seconds. Workspace data persists in ignored `data/workspaces.json`. Draft edits stay in memory while navigating and are cleared on sign-out.

Workspaces work locally with the Python API, or online with Supabase email/password
accounts and a shared database. For a free public website, follow
[`supabase/SETUP.md`](supabase/SETUP.md): run [`supabase/workspaces.sql`](supabase/workspaces.sql),
configure the public project URL/key, then run `python3 build_free_site.py` to package
assets for a dedicated GitHub Pages repository. Existing local accounts and events
are not automatically migrated. The older Gmail extension still uses personal reply
rules and is separate from event chat.

Run workspace behavior checks with `python3 -m unittest -v test_workspaces.py`.
