-- Pre-client "waiting room".
-- A lead you invite becomes a locked client workspace (portal_unlocked = false):
-- they can message you, upload files, and review/sign the Proposal, NDA and
-- Project Agreement. Only the document flagged unlocks_workspace (the Project
-- Agreement) opens the full client dashboard, and only after SRCcvde countersigns.

alter table public.client_documents
  add column if not exists unlocks_workspace boolean not null default false;

alter table public.clients
  add column if not exists prospect_note text;

-- Prospects can read the brief they submitted.
drop policy if exists "client_read_source_inquiry" on public.project_inquiries;
create policy "client_read_source_inquiry" on public.project_inquiries
  as permissive for select to authenticated
  using (exists (
    select 1 from public.clients c
    join public.client_memberships cm on cm.client_id = c.id
    where c.source_inquiry_id = project_inquiries.id
      and cm.user_id = (select auth.uid())));

-- Signable documents can be flagged as the one that unlocks the workspace.
drop function if exists public.create_signable_document(uuid, uuid, text, text, text, text);
create or replace function public.create_signable_document(
  p_client_id uuid, p_project_id uuid, p_name text, p_category text, p_content text,
  p_signature_kind text default 'signature', p_unlocks_workspace boolean default false)
returns uuid
language plpgsql
set search_path to 'public'
as $function$
declare
  v_document_id uuid;
  v_version_id uuid;
  v_client public.clients%rowtype;
  v_signer_user uuid;
  v_consent text;
begin
  if not private.is_src_staff() then raise exception 'not authorized'; end if;
  if p_signature_kind not in ('signature','acknowledgment') then raise exception 'invalid signature kind'; end if;
  if p_unlocks_workspace and p_signature_kind <> 'signature' then raise exception 'the workspace-unlocking agreement must be signed, not acknowledged'; end if;
  if char_length(trim(p_content)) < 20 then raise exception 'document content is too short'; end if;

  select * into v_client from public.clients where id=p_client_id;
  if not found then raise exception 'client not found'; end if;

  select user_id into v_signer_user from public.client_memberships
  where client_id=p_client_id order by created_at limit 1;

  insert into public.client_documents(client_id,project_id,name,category,state,client_visible,requires_signature,signature_kind,unlocks_workspace)
  values(p_client_id,p_project_id,trim(p_name),p_category,'requires_approval',true,true,p_signature_kind,coalesce(p_unlocks_workspace,false))
  returning id into v_document_id;

  insert into public.document_versions(document_id,version_number,content_snapshot,state)
  values(v_document_id,1,p_content,'sent')
  returning id into v_version_id;

  v_consent := case when p_signature_kind='signature'
    then 'I have reviewed this document and agree to use an electronic signature. By selecting Sign & Accept, I intend my electronic signature to have the same effect as my handwritten signature.'
    else 'I have reviewed this document. By selecting Reviewed & Acknowledged, I confirm my acknowledgment of this exact document version.'
  end;

  insert into public.signature_requests(document_id,document_version_id,client_id,project_id,signer_user_id,signer_name,signer_email,signer_side,signature_kind,sequence,consent_text)
  values(v_document_id,v_version_id,p_client_id,p_project_id,v_signer_user,v_client.primary_contact_name,v_client.primary_email,'client',p_signature_kind,1,v_consent);

  insert into public.signature_events(signature_request_id,event_type,actor_user_id,document_sha256)
  select sr.id,'requested',auth.uid(),dv.content_sha256
  from public.signature_requests sr
  join public.document_versions dv on dv.id=sr.document_version_id
  where sr.document_version_id=v_version_id and sr.signer_side='client';

  return v_document_id;
end
$function$;
revoke all on function public.create_signable_document(uuid, uuid, text, text, text, text, boolean) from public, anon;
grant execute on function public.create_signable_document(uuid, uuid, text, text, text, text, boolean) to authenticated;

-- Countersigning: only the workspace-unlocking agreement converts a prospect into a client.
create or replace function public.countersign_document(p_document_id uuid, p_legal_name text)
returns void
language plpgsql
set search_path to 'public'
as $function$
declare
  v_doc public.client_documents%rowtype;
  v_version public.document_versions%rowtype;
  v_request_id uuid;
  v_email text;
begin
  if not private.is_src_staff() then raise exception 'not authorized'; end if;
  if char_length(trim(p_legal_name)) < 2 then raise exception 'legal name is required'; end if;
  select * into v_doc from public.client_documents where id=p_document_id;
  if not found then raise exception 'document not found'; end if;
  if v_doc.signature_kind <> 'signature' then raise exception 'acknowledgments do not require a countersignature'; end if;
  if v_doc.state='final' then return; end if;
  select * into v_version from public.document_versions where document_id=p_document_id order by version_number desc limit 1;
  if not exists(select 1 from public.signature_requests where document_version_id=v_version.id and signer_side='client' and status='signed') then raise exception 'client signature required first'; end if;
  select email into v_email from public.profiles where id=auth.uid();

  insert into public.signature_requests(document_id,document_version_id,client_id,project_id,signer_user_id,signer_name,signer_email,signer_side,signature_kind,sequence,status,consent_text,signed_at,legal_name,signature_value,signed_content_sha256)
  values(p_document_id,v_version.id,v_doc.client_id,v_doc.project_id,auth.uid(),trim(p_legal_name),coalesce(v_email,'SRCcvde'),'srccvde','signature',2,'signed','SRCcvde countersignature for this exact document version.',now(),trim(p_legal_name),trim(p_legal_name),v_version.content_sha256)
  on conflict(document_version_id,signer_side,signer_email) do update
  set status='signed',signed_at=excluded.signed_at,legal_name=excluded.legal_name,signature_value=excluded.signature_value,signed_content_sha256=excluded.signed_content_sha256
  returning id into v_request_id;

  insert into public.signature_events(signature_request_id,event_type,actor_user_id,legal_name,document_sha256)
  values(v_request_id,'signed',auth.uid(),trim(p_legal_name),v_version.content_sha256);

  update public.document_versions set state='final' where id=v_version.id;
  update public.client_documents set state='final',fully_executed_at=now() where id=p_document_id;

  if v_doc.unlocks_workspace then
    update public.clients set portal_unlocked=true,status='active',prospect_note=null,updated_at=now() where id=v_doc.client_id;
    update public.project_inquiries set status='won',updated_at=now()
      where id=(select source_inquiry_id from public.clients where id=v_doc.client_id) and status <> 'won';
    if v_doc.project_id is not null then
      update public.projects set status='active',phase='building',updated_at=now() where id=v_doc.project_id;
      update public.project_milestones set status='completed',completed_at=coalesce(completed_at,now()),updated_at=now()
        where project_id=v_doc.project_id and milestone_key in ('introduction','discovery','planning','contract') and status <> 'completed';
      update public.project_milestones set status='current',updated_at=now()
        where project_id=v_doc.project_id and milestone_key='building';
    end if;
    insert into public.crm_activity(entity_type,entity_id,action,summary,actor_user_id,metadata)
    values('client',v_doc.client_id,'workspace_unlocked','Project Agreement executed; prospect became a client',auth.uid(),jsonb_build_object('document_id',p_document_id));
  end if;

  insert into public.signature_events(signature_request_id,event_type,actor_user_id,legal_name,document_sha256)
  values(v_request_id,'fully_executed',auth.uid(),trim(p_legal_name),v_version.content_sha256);
end $function$;

-- Inviting a lead now opens a locked waiting-room workspace instead of a finished client.
create or replace function public.convert_lead_to_client(p_inquiry_id uuid)
returns uuid
language plpgsql
set search_path to 'public'
as $function$
declare
  v_inquiry public.project_inquiries%rowtype;
  v_client_id uuid;
  v_project_id uuid;
begin
  if not private.is_src_staff() then raise exception 'not authorized'; end if;
  select * into v_inquiry from public.project_inquiries where id=p_inquiry_id for update;
  if not found then raise exception 'lead not found'; end if;
  select id into v_client_id from public.clients where source_inquiry_id=p_inquiry_id;
  if v_client_id is not null then return v_client_id; end if;

  insert into public.clients(source_inquiry_id,name,primary_contact_name,primary_email,status,portal_unlocked)
  values(p_inquiry_id,coalesce(nullif(trim(v_inquiry.company),''),v_inquiry.name),v_inquiry.name,lower(v_inquiry.email),'onboarding',false)
  returning id into v_client_id;

  insert into public.projects(client_id,source_inquiry_id,name,project_type,status,phase,progress)
  values(v_client_id,p_inquiry_id,coalesce(nullif(trim(v_inquiry.company),''),v_inquiry.project_type)||' — '||v_inquiry.project_type,v_inquiry.project_type,'planning','discovery',0)
  returning id into v_project_id;

  insert into public.project_milestones(project_id,milestone_key,title,description,position,status,client_visible)
  values
    (v_project_id,'introduction','Introduction','Project brief received',1,'completed',true),
    (v_project_id,'discovery','Discovery','Goals, requirements and fit',2,'current',true),
    (v_project_id,'planning','Planning','Scope, pricing and delivery plan',3,'upcoming',true),
    (v_project_id,'contract','Contract','Review and execute the project agreement',4,'upcoming',true),
    (v_project_id,'building','Building','Kickoff and project workspace setup',5,'upcoming',true),
    (v_project_id,'developing','Developing','Build and refine the agreed solution',6,'upcoming',true),
    (v_project_id,'qa_qc','QA/QC','Test quality, resolve issues, and prepare release',7,'upcoming',true),
    (v_project_id,'launch','Launch','Release the completed work',8,'upcoming',true),
    (v_project_id,'aftercare','Aftercare','Post-launch support and stabilization',9,'upcoming',true),
    (v_project_id,'end_of_service','End Of Service','Close out services and hand over final materials',10,'upcoming',true)
  on conflict (project_id,milestone_key) do nothing;

  insert into public.client_memberships(client_id,user_id,role)
  select v_client_id,im.user_id,'client' from public.inquiry_memberships im where im.inquiry_id=p_inquiry_id
  on conflict do nothing;

  update public.project_inquiries set status='contacted',updated_at=now()
    where id=p_inquiry_id and status='new';

  insert into public.crm_activity(entity_type,entity_id,action,summary,actor_user_id,metadata)
  values
    ('client',v_client_id,'prospect_invited','Lead opened in the waiting room',auth.uid(),jsonb_build_object('source_inquiry_id',p_inquiry_id)),
    ('project',v_project_id,'project_created','Prospect project workspace created',auth.uid(),jsonb_build_object('client_id',v_client_id));
  return v_client_id;
end
$function$;
