# SRCcvde — Project Handoff

The single living handoff doc for SRCcvde's software (website + client workspace).
Edit this file at the end of every build; don't create new handoff docs.
(`HANDOFF-CHECKLIST.md` is different: it's the client hand-off checklist inside the product.)

_Last updated: 2026-12-24_

---

## What exists

| Piece | Repo | Live at | Hosting |
|---|---|---|---|
| Marketing site + "Start a project" form | `SRCcvdeHQ/SRCcvde` | srccvde.com, www.srccvde.com | Cloudflare Pages project `srccvde-site` |
| Client workspace (CRM, waiting room, client dashboard) | `SRCcvdeHQ/SRCcvde-App` (this repo) | app.srccvde.com | Cloudflare Pages project `srccvde-workspace` |
| Database, auth, storage, server functions | (migrations + functions in this repo) | Supabase project `pszxarjungpoqvbwoblf` ("SRCcvde" org, **free plan**) | Supabase |

- Cloudflare account: `e59cc8c4b6d34ce2867993d9eda8c634` (DNS for srccvde.com lives here too).
- Owner login: `anthony@srccvde.com` (owner role, 2-step login required for staff).

## How to ship

Both repos: open a PR → **Checks** must pass (`npm audit --audit-level=high`, tests, build, browser tests) → merge → run the **"Deploy Cloudflare Pages"** workflow manually (Actions tab). Deploys are never automatic.

- Both repos use the GitHub environment `cloudflare-production` with secret `CLOUDFLARE_API_TOKEN` (Cloudflare token `github-srccvde-deploy`, Pages:Edit on this account only) and variable `CLOUDFLARE_ACCOUNT_ID`.
- Website: the public Supabase URL and publishable key live in `wrangler.jsonc` `vars` on purpose. With that file present, `wrangler pages deploy` **overwrites dashboard plain-text variables**, which is why the form kept breaking. `INTAKE_GATEWAY_SECRET` stays an encrypted Pages secret and must match the Supabase function secret of the same name.
- Database changes: add a file to `supabase/migrations/` **and** apply it to the Supabase project (it is not auto-applied).
- `check:functions` runs Deno, which refuses npm packages published **less than 24 hours ago**. If a fresh dependency bump fails CI, pin the newest patched version that's more than a day old.

## Current state (2026-12-17)

- **Data:** all October test data was wiped (inquiries, clients, projects, documents, signatures, invoices, test logins). Only the owner account remains. Storage buckets (`project-deliverables`, `executed-documents`, `billing-invoices`, `billing-receipts`, `handoff-archives`) were recreated private with their access policies. Size limits other than `handoff-archives` are best guesses.
- **Website:** redesign live (Nov 22). Intake form fixed and verified end-to-end on Dec 17 (test lead landed, then wiped).
- **Website UX review (Dec 24):** PR #11 on `SRCcvdeHQ/SRCcvde` (merged Dec 24, Members plan marked Recommended; **deploy blocked**: the website repo's `CLOUDFLARE_API_TOKEN` is still the pre-roll token, Cloudflare auth error 10000): pricing one column on phones, sticky mobile "Start a project" button, readable buttons/labels, tighter mobile spacing, removed the false "first 10 clients" launch-pricing copy (prices are permanent), added a "Why are your prices so low?" FAQ, trimmed em dashes. Brand voice stays "we" (team); no founder photo.
- **Waiting room (PR #40, live):**
  - Lead → **Invite to waiting room** (one click): creates a locked client workspace (`clients.portal_unlocked = false`) + project in Discovery, and emails the login.
  - Prospect sees: stages (Received → Talking → Proposal → Contract → Signed), your note (`clients.prospect_note`, edited on the client page), their brief, Messages, Files, Documents. Locked accounts only reach those routes.
  - Pre-client documents: Proposal, NDA, Service Agreement. Creating a **Service Agreement** for a locked client sets `client_documents.unlocks_workspace = true`.
  - Only countersigning that flagged agreement unlocks the workspace, marks the lead **won**, and moves the project to **Building**. Countersigning the NDA does not unlock anything.
  - Covered by `tests/waiting-room.test.mjs`. **Not yet clicked through live with a real second inbox.**

## Decisions on record

- SRCcvde stays its own brand. Keep the existing app and adapt it (decided against a rebuild on Dec 16).
- Prospects get access only when Anthony invites them (no auto-accounts from the public form).
- A prospect becomes a client only after Anthony **countersigns** the Service Agreement.
- Payment model (pending lawyer approval of contract changes): **no deposit**. The full invoice is due at the end. Nothing is transferred (site, code, domain) until paid. Unpaid finished projects are archived after **30 days**. Aftercare starts after payment.
- Payments: PayPal checkout, with Apple Pay + Google Pay through PayPal. Currently **sandbox only**.

## Next steps (in order)

0. **Website:** update the website repo's `CLOUDFLARE_API_TOKEN` secret, re-run Deploy Cloudflare Pages, then the "wow factor" pass: replace the generic AI-studio look (wireframe hero, serif italic, § / FIG labels), real work in the hero, real Science By Hugs screenshot, client quote (real words only), pick a "Recommended" plan.
1. **Live test of the waiting room** with a second email: submit form → invite → sign NDA + Service Agreement → countersign NDA (stays locked) → countersign Agreement (unlocks). Then delete the test records.
2. **Messages:** turn the client message log into a real two-way chat with email alerts on new messages (works for prospects and clients).
3. **Billing model:** single end-of-project invoice, hand-off locked until paid, 30-day unpaid archive, live PayPal with Apple Pay/Google Pay (needs Apple domain verification).
4. **Aftercare mode** after payment: change requests, 30-day window, paid extensions ($100 / 30d, $270 / 90d, $960 / 1yr).
5. **Contracts:** lawyer to approve the no-deposit terms. Update the Service Agreement template and the website copy to match.
6. Later: AI assist (summaries, drafted replies, weekly status).

## Known risks / watch list

- Supabase free plan **pauses projects after ~7 days idle**. Upgrade the SRCcvde org (or move the project) before the first paying client relies on it.
- Google Drive archive copies of executed documents live in the `srccvde@gmail.com` SRCcvde shared drive (`03 — Clients`). The Drive connector can't delete files the app created.
- Rotate `github-srccvde-deploy` if it's ever exposed again (it was rolled on Dec 17 after landing in a plain-text variable).
