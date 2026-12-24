-- Run once in Supabase SQL Editor. Safe to rerun.
begin;
create table if not exists public.svg_library (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
 name text not null default '',
 svg_original text not null,
 svg_converted text,
 source_url text,
 note text,
 created_at timestamptz default now(),
 updated_at timestamptz default now()
);
alter table public.svg_library add column if not exists client_id text;
update public.svg_library set client_id=id::text where client_id is null;
alter table public.svg_library alter column client_id set not null;
alter table public.svg_library alter column client_id set default gen_random_uuid()::text;
create unique index if not exists svg_library_owner_client_idx on public.svg_library(user_id,client_id);
alter table public.svg_library enable row level security;
revoke all on public.svg_library from anon;
grant select,insert,update,delete on public.svg_library to authenticated;
drop policy if exists "Manage own SVG records" on public.svg_library;
create policy "Manage own SVG records" on public.svg_library for all to authenticated using ((select auth.uid())=user_id) with check ((select auth.uid())=user_id);
-- Restrictive policy also guards against other permissive policies.
drop policy if exists "SVG owner isolation" on public.svg_library;
create policy "SVG owner isolation" on public.svg_library as restrictive for all to authenticated using ((select auth.uid())=user_id) with check ((select auth.uid())=user_id);
create or replace function public.svg_touch_updated_at() returns trigger language plpgsql set search_path='' as $$
begin new.updated_at=clock_timestamp(); return new; end;
$$;
drop trigger if exists svg_touch_updated_at on public.svg_library;
create trigger svg_touch_updated_at before update on public.svg_library for each row execute function public.svg_touch_updated_at();
-- One transaction for the entire requested batch; reject stale edits and deletes.
create or replace function public.svg_apply_changes(changes jsonb) returns void
language plpgsql security invoker set search_path='' as $$
declare c jsonb; owner_id uuid := auth.uid(); affected integer;
begin
 if owner_id is null then raise exception 'Authentication required'; end if;
 if jsonb_typeof(changes) <> 'array' or jsonb_array_length(changes)>1000 then raise exception 'Invalid change batch'; end if;
 for c in select value from jsonb_array_elements(changes) loop
   if c->>'op'='insert' then
     insert into public.svg_library(user_id,client_id,name,svg_original,svg_converted,source_url,created_at,updated_at)
     values(owner_id,c->>'id',coalesce(c->>'name',''),c->>'original',c->>'singleQuoted',c->>'sourceUrl',coalesce((c->>'savedAt')::timestamptz,now()),clock_timestamp());
   elsif c->>'op'='update' then
     update public.svg_library set name=coalesce(c->>'name',''),svg_original=c->>'original',svg_converted=c->>'singleQuoted',source_url=c->>'sourceUrl'
     where user_id=owner_id and client_id=c->>'id' and updated_at=(c->>'expected')::timestamptz;
     get diagnostics affected=row_count;
     if affected<>1 then raise exception 'SVG_CONFLICT: refresh and retry'; end if;
   elsif c->>'op'='delete' then
     delete from public.svg_library where user_id=owner_id and client_id=c->>'id' and updated_at=(c->>'expected')::timestamptz;
     get diagnostics affected=row_count;
     if affected<>1 then raise exception 'SVG_CONFLICT: refresh and retry'; end if;
   else raise exception 'Invalid operation'; end if;
 end loop;
end;
$$;
revoke all on function public.svg_apply_changes(jsonb) from public,anon;
grant execute on function public.svg_apply_changes(jsonb) to authenticated;
commit;
