# Quibly
## Join by code or QR

Select **Join** to enter an invite code or use **Scan QR code → Open camera**.
Owners can open an event and select **Show QR code** to share a scannable invite
and link. A phone’s Camera app can also open that link directly. Attendees sign
in first, then confirm **Join workspace**; scanning does not bypass membership.
Camera frames are decoded on-device and the camera stops when the dialog closes,
the join method changes, or the page is hidden. QR libraries and their licenses
are served locally from `web/vendor/`.

## Workspace navigation and editing

The sidebar lists **Pinned**, **My Workspaces**, and **Joined Workspaces**. Pin a
workspace with its pin icon; pinned events appear first, in the order pinned.
Unpinning returns the event to its owned/joined group. Pins are saved separately
for each account in this browser and do not sync across devices.

Owners can use the pencil icon beside a workspace to edit its name and description.
For an existing Supabase project, run `supabase/workspace_edit.sql` once in SQL Editor
to enable the owner-only update function. New installations get it automatically
when running the full `supabase/workspaces.sql`. Local Python mode supports editing
after restarting `server.py`. Invite codes, members, and chat history are retained.

## Co-hosts

Creators and co-hosts use **Host inbox** and **FAQ**, without an attendee Chat tab.
Hosted events appear under **Hosting** in the sidebar and on the home screen.
The creator also has a **Co-hosts** tab. Ask a teammate to join with the normal
code/QR invite, then select **Make co-host** beside their account. Multiple members
can co-host. Co-hosts can view/answer attendee questions, edit event details, and
share the attendee invite. Only the creator can add or remove hosting roles.
Removing a co-host keeps their membership and returns them to the attendee view.

For an existing Supabase project, run `supabase/cohosts.sql` in SQL Editor once
(or run the updated full `supabase/workspaces.sql`). It preserves existing events,
questions, answers, and memberships. New projects can run the full workspace setup.
Local mode supports the same roles after restarting `server.py`.

## Host Knowledge and automatic source passages

Hosts can add **pasted text**, **several public links**, **images**, or **documents**
in the **Knowledge** tab. Imports are drafts for review. Publish them to enable
automatic, cited passages for matching new attendee questions; questions without
a match go to the host inbox. This uses source text, not a paid AI service.

For existing Supabase projects, run `supabase/knowledge.sql` and deploy the
`import-source` function. Full step-by-step instructions and file limits are in
[`supabase/KNOWLEDGE_SETUP.md`](supabase/KNOWLEDGE_SETUP.md). New projects can run
the complete `supabase/workspaces.sql`, then deploy the function for public links.

Run all backend behavior checks with `python3 -m unittest -v test_workspaces.py test_knowledge.py`.

## Automatic-answer matching update

For existing Supabase installations, run `supabase/automatic_answers.sql` once.
Published material answers common natural phrasing with cited passages. Approved
host answers are reused automatically for repeats. Publishing a source retries
waiting questions; only questions without a clear answer stay in the host inbox.
Uploads marked **For review** must be published before they can answer attendees.

The database regression test reproduces the older matching failure, upgrades an
existing schema, verifies automatic replies and isolation, and reapplies the
migration. It uses an ephemeral PostgreSQL instance with fixture data:

```sh
deno run --no-config --no-lock --allow-read --allow-env tests/automatic_answers.ts
```

## Test multiple accounts on one device

Each browser tab has an independent sign-in. Sign in as a host, select
**Open another account**, and sign in/register as an attendee in the new tab.
Use the invite code to join, then ask questions and reply from the host tab.
Signing out affects that tab's session. Refreshing a tab keeps its account;
closing the tab ends its browser session (browser session restore may restore it).
The account email and browser-tab title help distinguish accounts.

Workspace pins still persist per account in this browser. Existing browser-wide
login data is migrated to the first refreshed tab and cleared from shared storage.
Use **Open another account** for a fresh sign-in; duplicating a tab may initially
copy the original session, so use the button for a fresh sign-in instead.


## Short answers and answer language

The hosted app can return only the requested facts (for example, `9 AM – 12 PM`)
with citations, instead of quoting a whole passage. Each account can choose an
**Answer language** in the top bar for new automatic replies, including replies
from sources written in another language. Preferences are saved in this browser.

This upgrade uses Gemini's limited free tier and requires a provider key stored
only in Supabase secrets, the `concise_answers.sql` migration after the current
`semantic_search.sql`, redeploying both answer/preparation functions, and preparing
published sources again. Existing chat history is preserved. Follow the exact
steps in [Knowledge setup, section 5](supabase/KNOWLEDGE_SETUP.md#5-short-answers-and-preferred-answer-language).


## Organization-provided AI replies

Hosts can select **Knowledge → Automatic reply style → Conversational AI** for
natural, cited answers, or keep **Concise answers**. The organization running the
deployment supplies and funds the Gemini connection; attendees need no AI account,
key, or payment details. Both styles stay grounded in workspace knowledge.

Run `supabase/workspace_ai.sql` after the previous answer migrations, enable the
connection in Supabase secrets, redeploy `semantic-search`, and publish the website.
Organization administrators can set a monthly limit on conversational attempts per
workspace. This is a request allowance, not a monetary spending cap or a subscription
payment system. Full setup is in [Knowledge setup, section 6](supabase/KNOWLEDGE_SETUP.md#6-organization-provided-conversational-ai).
