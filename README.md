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
