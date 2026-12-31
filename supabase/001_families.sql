-- Flying Cat: families, children, homework, progress.
-- The tables live in a schema that the API does not expose. Everything goes through the functions below:
-- a parent proves who they are by signing in, a child's device by the secret in its private link.
create schema if not exists fc;
revoke all on schema fc from public, anon, authenticated;

create table fc.families (id uuid primary key default gen_random_uuid(), created_at timestamptz not null default now());
create table fc.parents (user_id uuid primary key references auth.users(id) on delete cascade,
  family_id uuid not null references fc.families(id) on delete cascade, joined_at timestamptz not null default now());
create index on fc.parents(family_id);
create table fc.children (id uuid primary key default gen_random_uuid(),
  family_id uuid not null references fc.families(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 20), dob date,
  token text not null unique default encode(extensions.gen_random_bytes(16),'hex'),
  settings jsonb not null default '{}', state jsonb not null default '{}', rev int not null default 0,
  seen_at timestamptz, created_at timestamptz not null default now());
create index on fc.children(family_id);
create table fc.answers (seq bigint generated always as identity primary key,
  child_id uuid not null references fc.children(id) on delete cascade, id text not null,
  day text not null, topic text not null, item text not null, ok boolean not null, wrong text not null default '', secs numeric not null default 0,
  unique (child_id, id));
create table fc.invites (code_hash text primary key, family_id uuid not null references fc.families(id) on delete cascade,
  expires_at timestamptz not null);
create index on fc.invites(family_id);
alter table fc.families enable row level security; alter table fc.parents enable row level security;
alter table fc.children enable row level security; alter table fc.answers enable row level security; alter table fc.invites enable row level security;

create function fc.my_family() returns uuid language sql stable security definer set search_path='' as
$$ select family_id from fc.parents where user_id = auth.uid() $$;

-- The child, only if it belongs to the signed-in parent's family
create function fc.my_child(p_child uuid) returns fc.children language plpgsql stable security definer set search_path='' as $$
declare c fc.children; begin
  select * into c from fc.children where id = p_child and family_id = fc.my_family();
  if c.id is null then raise exception 'not_found' using errcode = 'P0002'; end if; return c; end $$;

create function fc.add_answers(p_child uuid, p_answers jsonb) returns void language plpgsql security definer set search_path='' as $$
begin
  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then return; end if;
  if jsonb_array_length(p_answers) > 500 then raise exception 'too_many'; end if;
  insert into fc.answers(child_id, id, day, topic, item, ok, wrong, secs)
  select p_child, left(a->>6,40), left(coalesce(a->>0,''),10), left(coalesce(a->>1,''),80), left(coalesce(a->>2,''),200),
         coalesce(a->>3,'0') = '1', left(coalesce(a->>4,''),80), case when a->>5 ~ '^\d{1,3}(\.\d+)?$' then (a->>5)::numeric else 0 end
  from jsonb_array_elements(p_answers) with ordinality as t(a, n) where a->>6 is not null order by n
  on conflict (child_id, id) do nothing;
end $$;

-- ---------- parent ----------
create function public.parent_home() returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object(
    'parents', coalesce((select jsonb_agg(u.email order by p.joined_at) from fc.parents p join auth.users u on u.id = p.user_id where p.family_id = fc.my_family()), '[]'),
    'children', coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'dob',c.dob,'token',c.token,'settings',c.settings,'state',c.state,'rev',c.rev,'seen',c.seen_at) order by c.created_at)
      from fc.children c where c.family_id = fc.my_family()), '[]')) $$;

create function public.parent_add_child(p_name text, p_dob date) returns uuid language plpgsql security definer set search_path='' as $$
declare f uuid := fc.my_family(); k uuid; begin
  if auth.uid() is null then raise exception 'sign_in'; end if;
  if f is null then insert into fc.families default values returning id into f; insert into fc.parents(user_id, family_id) values (auth.uid(), f); end if;
  if (select count(*) from fc.children where family_id = f) >= 6 then raise exception 'too_many'; end if;
  insert into fc.children(family_id, name, dob) values (f, trim(p_name), p_dob) returning id into k; return k; end $$;

create function public.parent_edit_child(p_child uuid, p_name text, p_dob date) returns void language plpgsql security definer set search_path='' as $$
declare c fc.children := fc.my_child(p_child); begin update fc.children set name = trim(p_name), dob = p_dob where id = c.id; end $$;

create function public.parent_set_homework(p_child uuid, p_settings jsonb) returns void language plpgsql security definer set search_path='' as $$
declare c fc.children := fc.my_child(p_child); begin
  if jsonb_typeof(p_settings) <> 'object' or pg_column_size(p_settings) > 20000 then raise exception 'too_big'; end if;
  update fc.children set settings = p_settings where id = c.id; end $$;

-- The last 2,000 answers, oldest first, in the shape that the game uses
create function public.parent_answers(p_child uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare c fc.children := fc.my_child(p_child); begin
  return coalesce((select jsonb_agg(jsonb_build_array(day, topic, item, case when ok then 1 else 0 end, wrong, secs) order by seq)
    from (select * from fc.answers where child_id = c.id order by seq desc limit 2000) a), '[]'); end $$;

-- Progress brought over from an earlier version; it never replaces the position of a child who has already flown
create function public.parent_import(p_child uuid, p_state jsonb, p_answers jsonb) returns boolean language plpgsql security definer set search_path='' as $$
declare c fc.children := fc.my_child(p_child); begin
  if pg_column_size(p_state) > 200000 then raise exception 'too_big'; end if;
  perform fc.add_answers(c.id, p_answers);
  if p_state is null then return true; end if;
  update fc.children set state = p_state, rev = rev + 1 where id = c.id and coalesce((state->>'n')::int, 0) = 0; return found; end $$;

-- A new private link; the old one stops working
create function public.parent_new_link(p_child uuid) returns text language plpgsql security definer set search_path='' as $$
declare c fc.children := fc.my_child(p_child); t text := encode(extensions.gen_random_bytes(16),'hex'); begin
  update fc.children set token = t where id = c.id; return t; end $$;

-- A code for the other parent: one use, seven days
create function public.parent_invite() returns text language plpgsql security definer set search_path='' as $$
declare f uuid := fc.my_family(); k text := upper(encode(extensions.gen_random_bytes(8),'hex')); begin
  if f is null then raise exception 'no_family'; end if;
  delete from fc.invites where family_id = f or expires_at < now();
  insert into fc.invites values (encode(extensions.digest(k,'sha256'),'hex'), f, now() + interval '7 days'); return k; end $$;

create function public.parent_join(p_code text) returns boolean language plpgsql security definer set search_path='' as $$
declare f uuid; begin
  if auth.uid() is null then raise exception 'sign_in'; end if;
  if fc.my_family() is not null then raise exception 'has_family'; end if;
  delete from fc.invites where code_hash = encode(extensions.digest(upper(regexp_replace(p_code,'[^0-9A-Za-z]','','g')),'sha256'),'hex') and expires_at > now() returning family_id into f;
  if f is null then return false; end if;
  insert into fc.parents(user_id, family_id) values (auth.uid(), f); return true; end $$;

-- ---------- child's device ----------
-- Sends new answers, and the game's state if it changed. The state is kept only if the device had seen the latest one;
-- otherwise the device gets that one back, merges and tries again.
create function public.child_sync(p_token text, p_rev int, p_state jsonb, p_answers jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c fc.children; saved boolean := false; begin
  if p_token !~ '^[0-9a-f]{32}$' then return jsonb_build_object('unknown', true); end if;
  select * into c from fc.children where token = p_token for update;
  if c.id is null then return jsonb_build_object('unknown', true); end if;
  perform fc.add_answers(c.id, p_answers);
  if p_state is not null and p_rev = c.rev then
    if jsonb_typeof(p_state) <> 'object' or pg_column_size(p_state) > 200000 then raise exception 'too_big'; end if;
    update fc.children set state = p_state, rev = rev + 1, seen_at = now() where id = c.id; c.rev := c.rev + 1; saved := true;
  else update fc.children set seen_at = now() where id = c.id; end if;
  return jsonb_build_object('name', c.name, 'dob', c.dob, 'settings', c.settings, 'rev', c.rev, 'saved', saved,
    'state', case when saved or p_rev = c.rev then null else c.state end); end $$;

revoke execute on all functions in schema fc from public, anon, authenticated;
revoke execute on function public.parent_home(), public.parent_add_child(text,date), public.parent_edit_child(uuid,text,date), public.parent_set_homework(uuid,jsonb),
  public.parent_answers(uuid), public.parent_import(uuid,jsonb,jsonb), public.parent_new_link(uuid), public.parent_invite(), public.parent_join(text), public.child_sync(text,int,jsonb,jsonb) from public, anon, authenticated;
grant execute on function public.parent_home(), public.parent_add_child(text,date), public.parent_edit_child(uuid,text,date), public.parent_set_homework(uuid,jsonb),
  public.parent_answers(uuid), public.parent_import(uuid,jsonb,jsonb), public.parent_new_link(uuid), public.parent_invite(), public.parent_join(text) to authenticated;
grant execute on function public.child_sync(text,int,jsonb,jsonb) to anon, authenticated;
