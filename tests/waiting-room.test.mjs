import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import { PGlite } from "@electric-sql/pglite";

// Pre-client waiting room: invite → locked workspace → sign NDA/Proposal/Agreement →
// only the countersigned Project Agreement unlocks the full client dashboard.
test("waiting room stays locked until the Project Agreement is countersigned", async () => {
  const db = new PGlite();
  try {
    await db.exec(`
      create role anon; create role authenticated; create role service_role bypassrls;
      create schema auth; create schema storage; create schema vault; create schema extensions;
      create function extensions.digest(text,text) returns bytea language sql immutable as $$select sha256(convert_to($1,'UTF8'))$$;
      create table auth.users(id uuid primary key,email text,raw_user_meta_data jsonb default '{}');
      create function auth.uid() returns uuid language sql stable as $$select (nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid $$;
      create function auth.jwt() returns jsonb language sql stable as $$select coalesce(nullif(current_setting('request.jwt.claims',true),'')::jsonb,'{}'::jsonb)$$;
      create function auth.role() returns text language sql stable as $$select auth.jwt()->>'role'$$;
      create table storage.objects(id uuid primary key default gen_random_uuid(),bucket_id text,name text);
      alter table storage.objects enable row level security;
      create function storage.foldername(text) returns text[] language sql immutable as $$select string_to_array($1,'/')$$;
      create table vault.decrypted_secrets(id uuid, name text, decrypted_secret text);
      grant usage on schema auth,storage to anon,authenticated,service_role;
      grant all on storage.objects to authenticated,service_role;
    `);
    let baseline = await readFile("supabase/baseline/schema.sql", "utf8");
    baseline = baseline.replace(/^create extension.*;$/gm, "");
    await db.exec(baseline);
    const files = (await readdir("supabase/migrations"))
      .filter(
        (f) =>
          f.endsWith("_enforce_active_access_and_atomic_intake.sql") ||
          f.endsWith("_prospect_waiting_room.sql"),
      )
      .sort();
    for (const f of files)
      await db.exec(await readFile(`supabase/migrations/${f}`, "utf8"));

    const staff = "00000000-0000-4000-8000-0000000000aa",
      prospect = "00000000-0000-4000-8000-0000000000bb",
      stranger = "00000000-0000-4000-8000-0000000000cc";
    await db.exec(
      `alter table auth.users disable trigger on_auth_user_created_src_app;`,
    );
    await db.query(
      `insert into auth.users(id,email) values($1,'owner@example.test'),($2,'pat@example.test'),($3,'other@example.test')`,
      [staff, prospect, stranger],
    );
    await db.query(
      `insert into public.profiles(id,email,full_name) values($1,'owner@example.test','Owner')`,
      [staff],
    );
    await db.query(
      `insert into public.app_memberships(user_id,role,status) values($1,'owner','active'),($2,'client','active'),($3,'client','active')`,
      [staff, prospect, stranger],
    );
    // Notification fan-out needs managed services; not under test here.
    for (const t of [
      "client_documents",
      "signature_requests",
      "project_inquiries",
      "projects",
      "project_milestones",
    ])
      await db.exec(`alter table public.${t} disable trigger user`);

    const { rows: leads } = await db.query(
      `insert into public.project_inquiries(name,email,company,project_type,budget_range,timeline,involvement,details,request_id)
       values('Pat Prospect','pat@example.test','Pat Co','Website','$300–$500','2-4 weeks','Not sure yet','A website for my cleaning business, please.',gen_random_uuid()),
             ('Other Lead','other@example.test',null,'Web app','$500+','Flexible','Not sure yet','Somebody else entirely, keep private.',gen_random_uuid())
       returning id`,
    );
    const as = async (uid, aal, sql, params = []) => {
      await db.exec("begin");
      try {
        await db.query(
          `select set_config('request.jwt.claims',$1,true), set_config('role','authenticated',true)`,
          [
            JSON.stringify({
              sub: uid,
              aal,
              email:
                uid === prospect
                  ? "pat@example.test"
                  : uid === stranger
                    ? "other@example.test"
                    : "owner@example.test",
              role: "authenticated",
            }),
          ],
        );
        const r = await db.query(sql, params);
        await db.exec("commit");
        return r;
      } catch (e) {
        await db.exec("rollback");
        throw e;
      }
    };

    // Invite: lead becomes a locked workspace, not a won client.
    const {
      rows: [{ id: clientId }],
    } = await as(staff, "aal2", `select public.convert_lead_to_client($1) id`, [
      leads[0].id,
    ]);
    await db.query(
      `insert into public.client_memberships(user_id,client_id) values($1,$2)`,
      [prospect, clientId],
    );
    let { rows: c } = await db.query(
      `select c.portal_unlocked, c.status, i.status lead_status, p.phase from public.clients c join public.project_inquiries i on i.id=c.source_inquiry_id join public.projects p on p.client_id=c.id where c.id=$1`,
      [clientId],
    );
    assert.deepEqual(c[0], {
      portal_unlocked: false,
      status: "onboarding",
      lead_status: "contacted",
      phase: "discovery",
    });

    // Prospect sees their own brief, never another lead's.
    const own = await as(
      prospect,
      "aal1",
      `select details from public.project_inquiries`,
    );
    assert.equal(own.rows.length, 1);
    assert.match(own.rows[0].details, /cleaning business/);
    const strangerView = await as(
      stranger,
      "aal1",
      `select id from public.project_inquiries`,
    );
    assert.equal(strangerView.rows.length, 0);

    const {
      rows: [{ id: projectId }],
    } = await db.query(`select id from public.projects where client_id=$1`, [
      clientId,
    ]);
    const content =
      "This document contains enough words to satisfy the minimum length check.";
    const create = (name, category, kind, unlocks) =>
      as(
        staff,
        "aal2",
        `select public.create_signable_document($1,$2,$3,$4,$5,$6,$7) id`,
        [clientId, projectId, name, category, content, kind, unlocks],
      ).then((r) => r.rows[0].id);
    await assert.rejects(
      create("Bad", "agreement", "acknowledgment", true),
      /must be signed/,
    );
    const nda = await create(
      "Mutual Confidentiality Agreement",
      "agreement",
      "signature",
      false,
    );
    const agreement = await create(
      "Service Agreement",
      "agreement",
      "signature",
      true,
    );
    const signAll = async (docId) => {
      const { rows } = await db.query(
        `select id from public.signature_requests where document_id=$1 and signer_side='client'`,
        [docId],
      );
      await as(prospect, "aal1", `select public.sign_document($1,$2,$3,true)`, [
        rows[0].id,
        "Pat Prospect",
        "Pat Prospect",
      ]);
    };
    await signAll(nda);
    await signAll(agreement);

    // Countersigning the NDA must NOT unlock the workspace.
    await as(staff, "aal2", `select public.countersign_document($1,$2)`, [
      nda,
      "Anthony Hugershoff",
    ]);
    ({ rows: c } = await db.query(
      `select portal_unlocked from public.clients where id=$1`,
      [clientId],
    ));
    assert.equal(c[0].portal_unlocked, false);

    // Countersigning the Project Agreement converts the prospect into a client.
    await as(staff, "aal2", `select public.countersign_document($1,$2)`, [
      agreement,
      "Anthony Hugershoff",
    ]);
    ({ rows: c } = await db.query(
      `select c.portal_unlocked, c.status, i.status lead_status, p.status project_status, p.phase,
        (select status from public.project_milestones where project_id=p.id and milestone_key='contract') contract,
        (select status from public.project_milestones where project_id=p.id and milestone_key='building') building
       from public.clients c join public.project_inquiries i on i.id=c.source_inquiry_id join public.projects p on p.client_id=c.id where c.id=$1`,
      [clientId],
    ));
    assert.deepEqual(c[0], {
      portal_unlocked: true,
      status: "active",
      lead_status: "won",
      project_status: "active",
      phase: "building",
      contract: "completed",
      building: "current",
    });
  } finally {
    await db.close();
  }
});
