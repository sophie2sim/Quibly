# Enable Knowledge uploads and automatic source passages

Quibly's Knowledge tab accepts pasted text, batches of public links, images, and
documents. It extracts text into review drafts. Hosts publish the sources, then
new attendee questions can receive matching passages with source citations.
The original setup uses keyword matching. For short, translated answers using an AI provider’s limited free tier, follow section 5 below. Host-approved answers are reused for repeated or equivalent questions. Questions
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

## 4. Enable hybrid semantic search (new)

The original automatic-answer setup uses PostgreSQL full-text/keyword matching. To add meaning-based retrieval while keeping the existing upload flow and source citations:

1. Run [`semantic_search.sql`](semantic_search.sql) in Supabase **SQL Editor** after `workspaces.sql`, `cohosts.sql`, `knowledge.sql`, and `automatic_answers.sql` have been applied. It enables `pgvector`, adds a 384-dimensional embedding column to existing passages, and installs workspace-scoped RPCs. It does not delete existing data.
2. Deploy two Edge Functions named exactly `prepare-knowledge` and `semantic-search`, using the tracked code in `functions/prepare-knowledge/index.ts` and `functions/semantic-search/index.ts`. In the Supabase Dashboard, create each function and paste the corresponding `index.ts` file contents.
3. Keep the normal Supabase Edge Function JWT verification enabled for both functions. They use the signed-in user's token and database permissions; the original retrieval-only version did not need an external AI API key. The current short-answer upgrade needs the secrets described in section 5.
4. Rebuild the GitHub Pages site from the updated frontend by running `python3 build_free_site.py` in the project folder, then publish the updated `free-site/` contents (or the generated `quibly-free-site.zip`) to your existing Pages deployment.
5. Refresh the Quibly site. As a host/co-host, open **Knowledge** and click **Prepare automatic answers** after publishing sources. Preparation processes published passages in small batches. Existing published sources and newly published sources are both included when the button is run.
6. Ask a question from an attendee account. Quibly first uses its existing exact/keyword answers; if no answer was found, the hosted site calls `semantic-search`. A sufficiently strong, unambiguous match returns the original passage with its source citation. Weak or competing matches remain in the host inbox.

The embedding model is Supabase's built-in `gte-small` (384 dimensions). It runs inside Supabase Edge Functions and does not require an external model-provider account. Embeddings from other models must not be mixed with these vectors.

**Important limitations:** This is retrieval, not generated question answering. It returns a supporting passage rather than rewriting it. Similarity thresholds are conservative starting values and should be evaluated against real event questions, especially dates versus registration deadlines. Local Python mode continues to use its existing keyword retrieval; this first semantic implementation is for the hosted Supabase website. If a passage is edited or newly published, run **Prepare automatic answers** again to embed the new passages.


## 5. Short answers and preferred answer language

This upgrade replaces passage dumps with minimal, source-supported answers, such
as `9 AM – 12 PM`. The attendee chooses **Answer language** in the top bar. It
applies to new automatic replies, independently of the question/source language.
The preference is stored per account in this browser; it does not sync to other
devices. Existing historical messages and human host replies are not rewritten.
The app interface and source titles remain in their original language.

### Do these steps in order

1. In the Supabase SQL Editor, run the current [`semantic_search.sql`](semantic_search.sql),
   then run [`concise_answers.sql`](concise_answers.sql). Use the updated local files.
   These preserve your accounts, workspaces, source text, and chat history.
   The second script disables the old full-passage source-answer path and invalidates
   older embeddings once. Do not rerun older setup scripts afterwards without
   reapplying these two upgrades in this order.
2. Create a Gemini API key in [Google AI Studio](https://aistudio.google.com/api-keys).
   Use a project without paid billing if you want usage limited to free quotas.
   Availability and quotas depend on account, region, and model. Do not share the key
   in chat, GitHub, screenshots, or `supabase-config.js`.
3. In **Supabase → Edge Functions → Secrets**, add:
   - `GEMINI_API_KEY`: your Gemini key.
   - `GEMINI_MODEL`: `gemini-3.5-flash-lite` (the default). If unavailable to your
     account, use an available text model with structured JSON output and a free tier.
   Supabase already supplies `SUPABASE_URL`, `SUPABASE_ANON_KEY`, and
   `SUPABASE_SERVICE_ROLE_KEY`. Never copy the service-role key into the website.
4. Replace and **deploy** the code of both existing functions:
   - **semantic-search**: [`functions/semantic-search/index.ts`](functions/semantic-search/index.ts).
   - **prepare-knowledge**: [`functions/prepare-knowledge/index.ts`](functions/prepare-knowledge/index.ts).
   Each is self-contained: paste its entire file into that function's `index.ts`.
   Saving the editor without deploying does not update the running function.
   Keep gateway JWT checking enabled if it already works with your project.
   Both functions also authorize requests through Supabase's authenticated RPCs.
   Leave **import-source** as it is.
5. Publish the updated `web/` files using the existing GitHub Actions deployment.
   For manual uploads, run `python3 build_free_site.py` and publish the resulting
   `free-site/` folder. No provider key belongs in either output.
6. Refresh Quibly, open **Knowledge**, and click **Prepare automatic answers**.
   Do this for existing published sources too. Preparation translates passages
   into English for `gte-small` search, while keeping the original source text
   for answer generation and citations. Rerun preparation after source edits.
7. In an attendee tab, choose **Answer language**, then ask a new question.

The new function translates the query for search, retrieves published passages
from that workspace, then asks Gemini for only the requested facts in the chosen
language. It verifies original-language evidence quotes and rechecks publication
before saving a reply. The database only accepts generated answers from the
server-side function. Concurrent host replies are preserved. These safeguards
reduce unsupported answers but do not make model answers infallible.

Missing/contradictory evidence goes to the hosts. If the provider is unavailable,
the new question stays saved for a host; the app shows a setup/quota error rather
than silently returning the entire passage. Preparation saves progress in small
batches, so a quota interruption can be resumed later. Free quotas are limited;
this adds provider requests for preparation and new automatic answers.

Google's unpaid API terms may permit using submitted content to improve its
products. Questions and retrieved published passages are sent to Google; full
private draft sources are not used. Review the current
[pricing and data-use table](https://aistudio.google.com/docs/pricing) and
[terms](https://aistudio.google.com/docs/terms) before uploading sensitive material.
Image/scanned-document OCR is still configured for English; translation cannot
recover characters that the original OCR failed to read. Text, webpage, and
text-based document extraction preserve non-English characters.

This upgrade is for the hosted Supabase app. Local Python mode keeps its existing
source matcher and disables the language selector.

Checks (no provider key or live database needed):

```sh
deno test --no-config --no-lock tests/short_answers_test.ts
deno run --no-config --no-lock --allow-read --allow-env tests/short_answers_db.ts
```

After deployment, publish `Horario: de 9:00 a 12:00. Traiga una botella de agua.`,
prepare it, select English, and ask `What time does it run?`. Expect only the time
range plus its citation. Select Spanish and ask again; the reply should be in
Spanish. Ask about an unstated refund policy and verify it stays for the host.


## 6. Organization-provided conversational AI

Workspace hosts can choose **Knowledge → Automatic reply style → Conversational AI**
for natural replies, or **Concise answers** for brief facts. Both use published
workspace knowledge, citations, and the attendee's answer language. Semantic
search remains the retrieval step in both modes, so large libraries do not have
to be sent in full to the model. Concise mode retains the existing paid/free-tier
translation and extraction calls; it is not a zero-provider-cost mode.

The deployment administrator supplies the Gemini connection and its billing
account. Neither attendees nor workspace hosts enter payment details or API keys
in Quibly. This adds an organization-provided capability switch; it does not create
subscriptions, charge users, or integrate a payment processor.

### Activate it

1. Finish section 5 first, then run [`workspace_ai.sql`](workspace_ai.sql) in
   Supabase SQL Editor. Existing workspaces default to concise replies.
2. In Supabase **Edge Functions → Secrets**, keep `GEMINI_API_KEY` and add:
   - `QUIBLY_AI_ENABLED`: `true` to allow conversational replies.
   - `QUIBLY_AI_MONTHLY_REQUEST_LIMIT`: e.g. `1000` (default), per workspace.
     Allowed range: 1–100000. Only the deployment administrator controls this.
   - Optional `GEMINI_CONVERSATIONAL_MODEL`: a Gemini text model available to your
     organization's provider project. Without this, conversational mode uses
     `GEMINI_MODEL`, or its existing default. Only final conversational answer
     generation uses this override; query/source translation uses the base model.
3. For provider-paid usage, the organization enables billing on the Gemini project
   associated with that key. Quibly does not enable billing automatically. See
   [Gemini billing](https://aistudio.google.com/docs/billing).
4. Redeploy **semantic-search** using the updated `functions/semantic-search/index.ts`.
   Publish the updated website files. This upgrade does not change source
   embeddings, so it does not require preparing sources again if section 5 is ready.
5. Hosts open **Knowledge**, choose a reply style, and click **Save reply style**.

The UI displays this month's conversational AI attempts. The database reserves
an attempt before inference, with atomic updates to prevent concurrent requests
from overshooting the request allowance. The period is the UTC calendar month.
Attempts are counted even if a provider call fails or no answer is supported;
retries consume another attempt. A completed question is not charged another
attempt when repeated requests reach the function. When the allowance is exhausted
or the organization disables AI, new conversational questions remain saved for
hosts, with an explanatory message. A host can switch back to concise replies.

This is a limit on conversational answer attempts, not a monetary spending cap.
Each attempt can make a query-translation call and an answer-generation call.
Concise replies, source preparation, and other provider use are separate and are
not included in this counter. Use the provider's own billing controls/usage
monitoring for the organization's overall spend. All workspaces in this deployment
share its provider account; separate organizations requiring independent billing
or credentials should use separate deployments until tenant billing is added.

Conversational replies are limited to 1–3 short sentences, 120 words, and 1000
characters. Concise replies keep their 400-character limit. Existing messages are
preserved, and a model response cannot overwrite a host reply. Unsupported or
contradictory material still goes to hosts in either mode.

If rerunning older database setup files, reapply the upgrades in order:
`semantic_search.sql`, `concise_answers.sql`, then `workspace_ai.sql`.


## Repair: published information stopped answering questions

Run [`answer_recovery.sql`](answer_recovery.sql) once in Supabase SQL Editor after
`workspace_ai.sql`. Redeploy **semantic-search** with its current `index.ts`, then
publish the updated website files. Refresh the attendee chat and choose **Try
automatic answer again** beneath a waiting question. No re-import, source deletion,
account reset, or re-indexing is required for this repair.

The repair fixes a PostgreSQL `numeric` versus `double precision` return-type error
in search scores. It also permits a bounded fallback to published text when some
passages lack embeddings, so re-indexing does not turn the existing library off.
The fallback considers at most eight passages and never includes drafts or other
workspaces. Preparation still improves coverage for large source libraries.
Original quotes can differ in whitespace due to webpage/OCR line wrapping; words,
numbers, punctuation, and publication still have to match. Responses retain their
short format, chosen language, citations, and workspace reply style.

Failed attempts now show the error beneath the question and offer a retry, rather
than leaving only a generic waiting message. Provider credentials, quota, model
availability, and deployed function versions must still be valid; the repair does
not bypass provider limits. Inline feedback is local to the open tab and is not
stored as an event-team answer.

Regression checks:

```sh
deno run --no-config --no-lock --allow-read --allow-env tests/answer_recovery_db.ts
```

The database fixture reproduces both the score-type error and missing unprepared
sources for `When was this tournament?`, then applies the repair and verifies the
short event date and citation can be saved. Provider generation is mocked in the
function tests; use a live retry to verify the deployed provider connection.
