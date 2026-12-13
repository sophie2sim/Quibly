# Enable Knowledge uploads and automatic source passages

Quibly's Knowledge tab accepts pasted text, batches of public links, images, and
documents. It extracts text into review drafts. Hosts publish the sources, then
new attendee questions can receive matching passages with source citations.
There is no paid AI provider or AI key. Matching is keyword-based, not generative
or semantic question answering. Host-approved answers are reused for repeated or equivalent questions. Questions
without a clear source match or approved answer stay in the host inbox.

## 1. Install the database update

For an existing event project with co-hosts installed:

1. Open the project's Supabase **SQL Editor → New query**.
2. Copy all of [`knowledge.sql`](knowledge.sql) into the editor and run it.
3. `Success. No rows returned` is expected.

If co-hosts were never installed, run the current complete
[`workspaces.sql`](workspaces.sql) instead. It includes the co-host, editing, and
knowledge updates. These scripts preserve existing events, accounts, and chats.
After all features are installed, use the current full `workspaces.sql` when
reapplying setup; older standalone migrations can replace the newer projections.

Text, image, and file imports work after this database step. Links additionally
need the function in the next step, because GitHub Pages cannot fetch arbitrary
websites on behalf of visitors.

## Update an already configured project

If you installed Knowledge before the automatic-matching update, run
[`automatic_answers.sql`](automatic_answers.sql) once in Supabase SQL Editor.
It rebuilds matching terms for existing published sources and retries unanswered
questions. You do not need to re-import files or redeploy the link reader.
Sources must show **Published**; items marked **For review** remain private drafts.

Matching recognizes common event phrasing (time/start, venue/address,
players/people, shoes/footwear) and skips conversational filler. Time and venue
queries require supporting evidence in the passage. Host-approved answers are
reused automatically, within the same event. This remains deterministic source
matching, not a general language model.

## 2. Deploy the public link reader

In the same Supabase project:

1. Open **Edge Functions → Deploy a new function → Via Editor** (the dashboard may
   label this **Create function**).
2. Name the function exactly **`import-source`**.
3. Replace its `index.ts` code with the contents of
   [`functions/import-source/index.ts`](functions/import-source/index.ts).
4. Deploy the function.
5. In the function settings, switch **Verify JWT with legacy secret** off if it is
   enabled. This code verifies each bearer token using Supabase Auth itself and
   then checks that the user is a host of the requested event. Turning off the
   older gateway check does not make the importer anonymous.

The normal `SUPABASE_URL` and `SUPABASE_ANON_KEY` environment values are provided
by Supabase. Do not put a service-role key, database password, or AI key in the
browser. No new provider account is needed.

If you already use the Supabase CLI, deploy the tracked source with:

```sh
supabase functions deploy import-source --project-ref YOUR_PROJECT_REF --no-verify-jwt
```

The function imports publicly readable HTTPS websites, public Google Docs text,
and public PDF/DOCX links. It does not use your browser's logged-in cookies or
open private Google Drive documents. Download a private file and use Documents,
or paste its text. Login-protected pages, paywalls, bot challenges, and content
that is rendered only with JavaScript may need the same fallback. Imported pages
are snapshots; changes at the original URL require re-importing.

## 3. Use Knowledge as a host

1. Refresh the published Quibly site, then open an event you host.
2. Open **Knowledge** and choose **Paste text**, **Links**, **Images**, or **Documents**.
3. Import one or several items. Images and scanned PDF pages use English OCR.
4. Expand a source to review/correct the extracted text and title.
5. Choose **Publish source**, or **Publish all drafts** after reviewing the batch.
6. Have an attendee ask about the material. A matching answer is labeled
   **Relevant source passage · automatic** and cites the source title/link.

Owners and co-hosts manage the same source library. Attendees cannot fetch full
source documents or manage the library; they can receive passages from published
sources in their own chat. Publish only material intended to be quoted to event
attendees. Hosts can see source-answered questions in the inbox's
**Automatically answered** section.

## File support and practical limits

- **Images:** PNG, JPEG, WebP. OCR reads text; it does not interpret diagrams or
  reason about photographs. Clear printed English text works best. Review errors.
- **Documents:** PDF, DOCX, TXT, Markdown, CSV, JSON. Old `.doc`, PowerPoint,
  spreadsheets, encrypted PDFs, and unsupported formats should be exported to PDF
  or pasted as text.
- Batches accept up to **10** files or links. Files are limited to **8 MB**, PDFs to
  **50 pages**, extracted text to **100,000 characters per source**, and each event
  to **60 sources**. Large scanned batches can take time on mobile devices.
- Original files are not retained in cloud storage. Extracted text, titles, and
  source URLs are stored in the workspace database. Image/document processing
  runs in the browser. The first OCR run downloads a language model and WebAssembly
  code from the libraries' CDNs; it needs an internet connection.
- Removing or unpublishing a source stops it from answering future questions.
  Earlier chat messages keep their historical answers/citations.
- Publishing or updating a published source retries waiting questions in the
  same event. Approving an answer also resolves waiting repeats of that question.
  Historical replies are not rewritten.
- Local Python mode supports text, images, documents, and source-based answers.
  Public-link fetching uses the hosted Supabase function. Empty local config and
  cloud config use separate accounts/data, as before.
- Supabase Free quotas and project-pausing behavior still apply. This is a bounded
  source-search prototype, not unlimited storage or a general AI assistant.

## Verification before sharing

Try a small text source such as `Parking is in lot B.`. Publish it, then ask
`Where is parking?` using a different attendee account. Verify the cited answer.
Ask an unrelated question and check that it goes to the host inbox. Unpublish the
source and ask again: it should no longer produce a source passage. Test a small
PDF/image and a public webpage too; these exercise different import paths.

Repository tests cover source isolation, publication, role permissions, updates,
and historical answers. Browser checks use real generated PDF/DOCX/image fixtures;
link-reader tests use mocked external pages/auth. The migration and deployed Edge
runtime must still be tested against your Supabase project after setup.

Official references:
[Dashboard function deployment](https://supabase.com/docs/guides/functions/quickstart-dashboard),
[Function authentication](https://supabase.com/docs/guides/functions/auth).
